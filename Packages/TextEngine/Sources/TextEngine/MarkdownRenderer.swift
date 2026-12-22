import Foundation

public struct MarkdownLimits: Sendable, Hashable {
    public var maxSourceBytes: Int
    public var maxNesting: Int
    public var maxChapters: Int
    public var maxTableColumns: Int
    public var maxHighlightedBytes: Int
    public var maxDelimitersPerParagraph: Int

    public init(
        maxSourceBytes: Int = 16 * 1_024 * 1_024, maxNesting: Int = 24, maxChapters: Int = 2_000,
        maxTableColumns: Int = 128, maxHighlightedBytes: Int = 256 * 1_024, maxDelimitersPerParagraph: Int = 2_000
    ) {
        self.maxSourceBytes = maxSourceBytes
        self.maxNesting = maxNesting
        self.maxChapters = maxChapters
        self.maxTableColumns = maxTableColumns
        self.maxHighlightedBytes = maxHighlightedBytes
        self.maxDelimitersPerParagraph = maxDelimitersPerParagraph
    }

    public static let standard = MarkdownLimits()
}

public enum MarkdownError: Error, Equatable, Sendable {
    case tooLarge
}

public struct MarkdownDocument: Sendable, Hashable {
    public struct Chapter: Sendable, Hashable {
        public let title: String
        public let body: String
    }

    public struct Heading: Sendable, Hashable {
        public let level: Int
        public let title: String
        public let id: String
        public let chapterIndex: Int
        public let fragment: String?
    }

    public let title: String?
    public let chapters: [Chapter]
    public let headings: [Heading]
}

public enum MarkdownRenderer {
    public static func render(
        _ source: String, limits: MarkdownLimits = .standard, chapterFileName: @escaping (Int) -> String
    ) throws -> MarkdownDocument {
        let (headings, next) = try prepare(source, limits: limits, chapterFileName: chapterFileName, textOnly: false)
        var chapters: [MarkdownDocument.Chapter] = []
        while let chapter = try next() { chapters.append(chapter) }
        let title = headings.first { $0.level == 1 }?.title ?? headings.first?.title
        return MarkdownDocument(title: title, chapters: chapters, headings: headings)
    }

    public static func chapterSource(
        _ source: String, limits: MarkdownLimits = .standard, chapterFileName: @escaping (Int) -> String
    ) throws -> () throws -> MarkdownDocument.Chapter? {
        try prepare(source, limits: limits, chapterFileName: chapterFileName, textOnly: true).1
    }

    private static func prepare(
        _ source: String, limits: MarkdownLimits, chapterFileName: @escaping (Int) -> String, textOnly: Bool
    ) throws -> ([MarkdownDocument.Heading], () throws -> MarkdownDocument.Chapter?) {
        guard source.utf8.count <= limits.maxSourceBytes else { throw MarkdownError.tooLarge }
        var parser = MDBlockParser(limits: limits)
        let blocks = parser.parse(try MDBlockParser.lines(source), depth: 0)
        guard !parser.exceededTableBudget else { throw MarkdownError.tooLarge }
        let levels = blocks.map { block -> Int? in
            if case let .heading(level, _) = block { return level }
            return nil
        }
        let points = MDChapterSplit.points(levels: levels, maxChapters: limits.maxChapters)
        let ranges = points.enumerated().map { offset, start in
            start..<(offset + 1 < points.count ? points[offset + 1] : blocks.count)
        }

        let inline = MDInlineParser(references: parser.references, limits: limits, textOnly: textOnly)
        var slugs = MDSlugger()
        var ids: [String] = []
        var chapterByID: [String: Int] = [:]
        var headings: [MarkdownDocument.Heading] = []
        var chapterTitles: [String?] = Array(repeating: nil, count: ranges.count)
        for (chapter, range) in ranges.enumerated() {
            try Task.checkCancellation()
            for blockIndex in range {
                MDBlock.visitHeadings(blocks[blockIndex], depth: 0, limit: limits.maxNesting) { level, text, isTopLevel in
                    let title = inline.plainText(text)
                    let id = slugs.slug(title)
                    ids.append(id)
                    if chapterByID[id] == nil { chapterByID[id] = chapter }
                    guard isTopLevel else { return }
                    if chapterTitles[chapter] == nil, !title.isEmpty { chapterTitles[chapter] = title }
                    if headings.count < 10_000 {
                        headings.append(MarkdownDocument.Heading(
                            level: level, title: title.isEmpty ? "제목 없음" : String(title.prefix(256)),
                            id: id, chapterIndex: chapter, fragment: blockIndex == range.lowerBound ? nil : id
                        ))
                    }
                }
            }
        }

        let chapterOfID = chapterByID
        let fragment: (String) -> String? = { id in
            chapterOfID[id].map { chapterFileName($0) + "#" + MDText.encodeFragment(id) }
        }
        var writer = MDWriter(inline: inline, limits: limits, headingIDs: ids, fragment: fragment)
        var remaining = 64 * 1_024 * 1_024
        var chapter = 0
        return (headings, {
            guard chapter < ranges.count else { return nil }
            try Task.checkCancellation()
            defer { chapter += 1 }
            let range = ranges[chapter]
            let capacity = min(remaining, 31 * 1_024 * 1_024)
            var output = MDOutput(remaining: capacity)
            for (index, block) in blocks[range].enumerated() {
                if index.isMultiple(of: 1024) { try Task.checkCancellation() }
                writer.write(block, depth: 0, into: &output)
                guard !output.exceeded else { throw MarkdownError.tooLarge }
            }
            remaining -= capacity - output.remaining
            let title = chapterTitles[chapter].map { String($0.prefix(256)) } ?? "챕터 \(chapter + 1)"
            return MarkdownDocument.Chapter(title: title, body: output.html)
        })
    }

    // Token colors need !important to override the reader's forced color.
    public static let stylesheet = """
    body pre.tv-code .tok-kw { color: color-mix(in srgb, #cf222e 70%, currentColor) !important; }
    body pre.tv-code .tok-str { color: color-mix(in srgb, #0a7d32 70%, currentColor) !important; }
    body pre.tv-code .tok-com { color: color-mix(in srgb, currentColor 55%, transparent) !important; font-style: italic; }
    body pre.tv-code .tok-num, body pre.tv-code .tok-lit { color: color-mix(in srgb, #0550ae 70%, currentColor) !important; }
    body pre.tv-code .tok-type { color: color-mix(in srgb, #8250df 70%, currentColor) !important; }
    body pre.tv-code .tok-fn { color: color-mix(in srgb, #953800 70%, currentColor) !important; }
    body pre.tv-code .tok-var, body pre.tv-code .tok-attr { color: color-mix(in srgb, #116329 60%, currentColor) !important; }
    body pre.tv-code .tok-key { color: color-mix(in srgb, #0550ae 70%, currentColor) !important; }
    pre.tv-code { white-space: pre-wrap; }
    li.tv-task { list-style: none; }
    li.tv-task input { margin-inline-end: 0.4em; }
    .tv-left { text-align: left; }
    figure.tv-mermaid { margin: 1em 0; text-align: center; }
    figure.tv-mermaid svg { max-width: 100%; height: auto; font-family: -apple-system, sans-serif; }
    .tv-image-alt { font-style: italic; opacity: 0.7; }
    """
}

indirect enum MDBlock {
    case heading(Int, String)
    case paragraph(String)
    case code(info: String, text: String)
    case quote([MDBlock])
    case list(MDList)
    case table(MDTable)
    case rule

    static func visitHeadings(
        _ block: MDBlock, depth: Int, limit: Int, _ visit: (Int, String, Bool) -> Void
    ) {
        guard depth <= limit else { return }
        switch block {
        case let .heading(level, text): visit(level, text, depth == 0)
        case let .quote(blocks):
            for child in blocks { visitHeadings(child, depth: depth + 1, limit: limit, visit) }
        case let .list(list):
            for item in list.items {
                for child in item.blocks { visitHeadings(child, depth: depth + 1, limit: limit, visit) }
            }
        default: break
        }
    }
}

struct MDList {
    var ordered: Bool
    var start: Int
    var loose: Bool
    var items: [MDListItem]
}

struct MDListItem {
    var task: Bool?
    var blocks: [MDBlock]
}

enum MDAlignment { case none, left, center, right }

struct MDTable {
    var header: [String]
    var alignments: [MDAlignment]
    var rows: [[String]]
}

struct MDReference {
    let url: String
    let title: String?
}

enum MDChapterSplit {
    static func points(levels: [Int?], maxChapters: Int) -> [Int] {
        let maxChapters = max(1, maxChapters)
        var counts: [Int: Int] = [:]
        for case let level? in levels { counts[level, default: 0] += 1 }
        guard let splitLevel = counts.keys.sorted().first(where: { counts[$0, default: 0] > 1 }) else { return [0] }
        var points = [0]
        for (index, level) in levels.enumerated() where index > 0 {
            if let level, level <= splitLevel { points.append(index) }
        }
        if points.count > maxChapters {
            let stride = (points.count + maxChapters - 1) / maxChapters
            points = points.enumerated().filter { $0.offset % stride == 0 }.map(\.element)
        }
        return points
    }
}

struct MDBlockParser {
    typealias Line = [UInt8]
    let limits: MarkdownLimits
    private(set) var references: [String: MDReference] = [:]
    private var remainingTableCells = 250_000
    private(set) var exceededTableBudget = false

    init(limits: MarkdownLimits) { self.limits = limits }

    static func lines(_ source: String) throws -> [Line] {
        var result: [Line] = []
        var current: Line = []
        var previousCR = false
        for (index, byte) in source.utf8.enumerated() {
            if index.isMultiple(of: 65_536) {
                try Task.checkCancellation()
            }
            guard result.count < 250_000 else { throw MarkdownError.tooLarge }
            if byte == 0x0A {
                if previousCR { previousCR = false; continue }
                result.append(expandTabs(current))
                current = []
            } else if byte == 0x0D {
                result.append(expandTabs(current))
                current = []
                previousCR = true
                continue
            } else {
                current.append(byte == 0 ? 0x20 : byte)
            }
            previousCR = false
        }
        result.append(expandTabs(current))
        return result
    }

    private static func expandTabs(_ line: Line) -> Line {
        guard line.contains(0x09) else { return line }
        var result: Line = []
        var index = 0
        while index < line.count, line[index] == 0x20 || line[index] == 0x09 {
            if line[index] == 0x09 {
                repeat { result.append(0x20) } while result.count % 4 != 0
            } else {
                result.append(0x20)
            }
            index += 1
        }
        result += line[index...]
        return result
    }

    private static func isSpaceOrTab(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }

    static func isBlank(_ line: Line) -> Bool { line.allSatisfy(isSpaceOrTab) }

    static func indent(_ line: Line) -> Int { line.prefix { $0 == 0x20 }.count }

    static func dropIndent(_ line: Line, _ count: Int) -> Line {
        Array(line.dropFirst(min(count, indent(line))))
    }

    static func string<C: Collection>(_ bytes: C) -> String where C.Element == UInt8 {
        String(decoding: bytes, as: UTF8.self)
    }

    private static func trimmed(_ line: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        var slice = line.drop(while: isSpaceOrTab)
        while let last = slice.last, isSpaceOrTab(last) { slice = slice.dropLast() }
        return slice
    }

    struct Fence {
        let character: UInt8
        let count: Int
        let indent: Int
        let info: String
    }

    static func fence(_ line: Line) -> Fence? {
        let indent = indent(line)
        guard indent <= 3 else { return nil }
        let rest = line.dropFirst(indent)
        guard let character = rest.first, character == UInt8(ascii: "`") || character == UInt8(ascii: "~") else { return nil }
        let count = rest.prefix { $0 == character }.count
        guard count >= 3 else { return nil }
        let info = rest.dropFirst(count)
        if character == UInt8(ascii: "`"), info.contains(UInt8(ascii: "`")) { return nil }
        return Fence(character: character, count: count, indent: indent, info: string(trimmed(info)))
    }

    static func isFenceClose(_ line: Line, _ fence: Fence) -> Bool {
        let indent = indent(line)
        guard indent <= 3 else { return false }
        let rest = line.dropFirst(indent)
        let count = rest.prefix { $0 == fence.character }.count
        return count >= fence.count && rest.dropFirst(count).allSatisfy { $0 == 0x20 }
    }

    static func atxHeading(_ line: Line) -> (Int, String)? {
        let indent = indent(line)
        let marker = UInt8(ascii: "#")
        guard indent <= 3, indent < line.count, line[indent] == marker else { return nil }
        let level = line[indent...].prefix { $0 == marker }.count
        let start = indent + level
        guard level <= 6, start == line.count || line[start] == 0x20 else { return nil }
        var content = trimmed(line[start...])
        let closing = content.reversed().prefix { $0 == marker }.count
        if closing == content.count { return (level, "") }
        if closing > 0, content[content.endIndex - closing - 1] == 0x20 {
            content = trimmed(content.dropLast(closing))
        }
        return (level, string(content))
    }

    static func isThematicBreak(_ line: Line) -> Bool {
        let indent = indent(line)
        guard indent <= 3, indent < line.count else { return false }
        let marker = line[indent]
        guard marker == UInt8(ascii: "-") || marker == UInt8(ascii: "*") || marker == UInt8(ascii: "_") else { return false }
        var count = 1
        for byte in line[(indent + 1)...] where byte != 0x20 {
            guard byte == marker else { return false }
            count += 1
        }
        return count >= 3
    }

    static func setextLevel(_ line: Line) -> Int? {
        let indent = indent(line)
        guard indent <= 3 else { return nil }
        let content = line[indent...].drop(while: isSpaceOrTab)
        guard let marker = content.first, marker == UInt8(ascii: "=") || marker == UInt8(ascii: "-"),
              content.drop(while: { $0 == marker }).allSatisfy(isSpaceOrTab) else { return nil }
        return marker == UInt8(ascii: "=") ? 1 : 2
    }

    static func isBlockQuote(_ line: Line) -> Bool {
        indent(line) <= 3 && line.dropFirst(indent(line)).first == UInt8(ascii: ">")
    }

    struct Marker {
        let ordered: Bool
        let delimiter: UInt8
        let start: Int
        let width: Int
        let content: Line
        var isEmpty: Bool { MDBlockParser.isBlank(content) }

        func continues(_ other: Marker) -> Bool { ordered == other.ordered && delimiter == other.delimiter }
    }

    static func listMarker(_ line: Line) -> Marker? {
        let indent = indent(line)
        guard indent <= 3, indent < line.count else { return nil }
        var index = indent
        let ordered: Bool
        let delimiter: UInt8
        var start = 1
        let first = line[index]
        if first == UInt8(ascii: "-") || first == UInt8(ascii: "+") || first == UInt8(ascii: "*") {
            ordered = false
            delimiter = first
            index += 1
        } else {
            let digits = line[index...].prefix { (0x30...0x39).contains($0) }
            guard (1...9).contains(digits.count), index + digits.count < line.count else { return nil }
            let mark = line[index + digits.count]
            guard mark == UInt8(ascii: ".") || mark == UInt8(ascii: ")") else { return nil }
            ordered = true
            delimiter = mark
            start = Int(string(digits)) ?? 1
            index += digits.count + 1
        }
        guard index == line.count || line[index] == 0x20 else { return nil }
        let spaces = line[index...].prefix { $0 == 0x20 }.count
        let blank = index + spaces >= line.count
        let width = blank || spaces > 4 ? index + 1 : index + spaces
        return Marker(ordered: ordered, delimiter: delimiter, start: start, width: width,
                      content: width < line.count ? Array(line[width...]) : [])
    }

    static func tableAlignments(_ line: Line) -> [MDAlignment]? {
        guard indent(line) <= 3, line.contains(UInt8(ascii: "-")) else { return nil }
        let cells = splitRow(string(line))
        guard !cells.isEmpty else { return nil }
        var result: [MDAlignment] = []
        for cell in cells {
            let bytes = Array(cell.utf8)
            let left = bytes.first == UInt8(ascii: ":"), right = bytes.last == UInt8(ascii: ":")
            let dashes = bytes.dropFirst(left ? 1 : 0).dropLast(right && bytes.count > 1 ? 1 : 0)
            guard !dashes.isEmpty, dashes.allSatisfy({ $0 == UInt8(ascii: "-") }) else { return nil }
            result.append(left && right ? .center : (right ? .right : (left ? .left : .none)))
        }
        return result
    }

    static func splitRow(_ row: String, maxCells: Int = 129) -> [String] {
        var text = Substring(row.trimmingCharacters(in: .whitespaces))
        if text.hasPrefix("|") { text = text.dropFirst() }
        if text.hasSuffix("|"), !text.hasSuffix("\\|") { text = text.dropLast() }
        var cells: [String] = []
        var current = ""
        var escaped = false
        var inCode = false
        for character in text {
            if escaped {
                current.append(character == "|" ? "|" : "\\")
                if character != "|" { current.append(character) }
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "`" {
                inCode.toggle()
                current.append(character)
            } else if character == "|", !inCode {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                if cells.count >= maxCells { return cells }
                current = ""
            } else {
                current.append(character)
            }
        }
        if escaped { current.append("\\") }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    static func interruptsParagraph(_ line: Line) -> Bool {
        if fence(line) != nil || atxHeading(line) != nil || isBlockQuote(line) || isThematicBreak(line) { return true }
        if let marker = listMarker(line), !marker.isEmpty, !marker.ordered || marker.start == 1 { return true }
        return false
    }

    mutating func parse(_ lines: [Line], depth: Int) -> [MDBlock] {
        var blocks: [MDBlock] = []
        var paragraph: [Line] = []
        func flush() {
            guard !paragraph.isEmpty else { return }
            var text = paragraph.map { Self.string($0) }.joined(separator: "\n")
            while text.last == " " { text.removeLast() }
            blocks.append(.paragraph(text))
            paragraph = []
        }
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if Self.isBlank(line) {
                flush()
                index += 1
                continue
            }
            let indent = Self.indent(line)
            if indent >= 4, paragraph.isEmpty {
                blocks.append(Self.indentedCode(lines, from: &index))
                continue
            }
            if let fence = Self.fence(line) {
                flush()
                blocks.append(Self.fencedCode(lines, from: &index, fence: fence))
                continue
            }
            if let (level, text) = Self.atxHeading(line) {
                flush()
                blocks.append(.heading(level, text))
                index += 1
                continue
            }
            if !paragraph.isEmpty, let level = Self.setextLevel(line) {
                let text = paragraph.map { Self.string(Self.trimmed($0[...])) }.joined(separator: "\n")
                paragraph = []
                blocks.append(.heading(level, text))
                index += 1
                continue
            }
            if Self.isThematicBreak(line) {
                flush()
                blocks.append(.rule)
                index += 1
                continue
            }
            if Self.isBlockQuote(line), depth < limits.maxNesting {
                flush()
                blocks.append(.quote(parse(Self.quotedLines(lines, from: &index), depth: depth + 1)))
                continue
            }
            if let marker = Self.listMarker(line), depth < limits.maxNesting,
               paragraph.isEmpty || (!marker.isEmpty && (!marker.ordered || marker.start == 1)) {
                flush()
                blocks.append(.list(parseList(lines, from: &index, first: marker, depth: depth)))
                continue
            }
            if line.contains(UInt8(ascii: "|")), index + 1 < lines.count,
               let alignments = Self.tableAlignments(lines[index + 1]),
               case let header = Self.splitRow(Self.string(line)),
               alignments.count == header.count, alignments.count <= limits.maxTableColumns {
                flush()
                index += 2
                guard let rows = tableRows(lines, from: &index, columns: header.count) else { return blocks }
                blocks.append(.table(MDTable(header: header, alignments: alignments, rows: rows)))
                continue
            }
            if paragraph.isEmpty, let definition = Self.referenceDefinition(line) {
                if references[definition.label] == nil { references[definition.label] = definition.reference }
                index += 1
                continue
            }
            paragraph.append(Self.dropIndent(line, indent))
            index += 1
        }
        flush()
        return blocks
    }

    private static func indentedCode(_ lines: [Line], from index: inout Int) -> MDBlock {
        var code: [Line] = []
        while index < lines.count, isBlank(lines[index]) || indent(lines[index]) >= 4 {
            code.append(dropIndent(lines[index], 4))
            index += 1
        }
        while let last = code.last, isBlank(last) { code.removeLast() }
        return .code(info: "", text: code.map { string($0) }.joined(separator: "\n"))
    }

    private static func fencedCode(_ lines: [Line], from index: inout Int, fence: Fence) -> MDBlock {
        index += 1
        var code: [Line] = []
        while index < lines.count, !isFenceClose(lines[index], fence) {
            code.append(dropIndent(lines[index], fence.indent))
            index += 1
        }
        index += 1
        return .code(info: fence.info, text: code.map { string($0) }.joined(separator: "\n"))
    }

    private static func quotedLines(_ lines: [Line], from index: inout Int) -> [Line] {
        var inner: [Line] = []
        while index < lines.count {
            let current = lines[index]
            if isBlockQuote(current) {
                var rest = Array(current.dropFirst(indent(current) + 1))
                if rest.first == 0x20 { rest.removeFirst() }
                inner.append(rest)
            } else if !isBlank(current), let last = inner.last, !isBlank(last),
                      !interruptsParagraph(current), fence(last) == nil {
                inner.append(current)
            } else {
                break
            }
            index += 1
        }
        return inner
    }

    private mutating func tableRows(_ lines: [Line], from index: inout Int, columns: Int) -> [[String]]? {
        var rows: [[String]] = []
        guard remainingTableCells >= columns else {
            exceededTableBudget = true
            return nil
        }
        remainingTableCells -= columns
        while index < lines.count, !Self.isBlank(lines[index]), !Self.interruptsParagraph(lines[index]) {
            guard remainingTableCells >= columns else {
                exceededTableBudget = true
                return nil
            }
            remainingTableCells -= columns
            var cells = Self.splitRow(Self.string(lines[index]), maxCells: columns)
            if cells.count > columns { cells.removeLast(cells.count - columns) }
            while cells.count < columns { cells.append("") }
            rows.append(cells)
            index += 1
        }
        return rows
    }

    private mutating func parseList(_ lines: [Line], from index: inout Int, first: Marker, depth: Int) -> MDList {
        var items: [[Line]] = []
        var current: [Line] = [first.content]
        var currentHasContent = !Self.isBlank(first.content)
        var width = first.width
        var sawBlank = false
        var loose = false
        index += 1
        while index < lines.count {
            let line = lines[index]
            if Self.isBlank(line) {
                current.append([])
                sawBlank = true
                index += 1
                continue
            }
            let lineIndent = Self.indent(line)
            if lineIndent >= width {
                let dropped = Self.dropIndent(line, width)
                if !loose, sawBlank, currentHasContent, lineIndent - width < 4,
                   Self.listMarker(dropped) == nil {
                    loose = true
                }
                current.append(dropped)
                currentHasContent = true
                sawBlank = false
                index += 1
                continue
            }
            if let marker = Self.listMarker(line), marker.continues(first), !Self.isThematicBreak(line) {
                if sawBlank { loose = true }
                items.append(current)
                current = [marker.content]
                currentHasContent = !Self.isBlank(marker.content)
                width = marker.width
                sawBlank = false
                index += 1
                continue
            }
            if !sawBlank, let last = current.last, !Self.isBlank(last), !Self.interruptsParagraph(line) {
                current.append(Array(Self.trimmed(line[...])))
                currentHasContent = true
                index += 1
                continue
            }
            break
        }
        items.append(current)
        var parsed: [MDListItem] = []
        for var item in items {
            while let last = item.last, Self.isBlank(last) { item.removeLast() }
            var task: Bool?
            if let firstLine = item.first, firstLine.count >= 3, firstLine[0] == UInt8(ascii: "["), firstLine[2] == UInt8(ascii: "]"),
               firstLine.count == 3 || firstLine[3] == 0x20 {
                switch firstLine[1] {
                case 0x20: task = false
                case UInt8(ascii: "x"), UInt8(ascii: "X"): task = true
                default: break
                }
                if task != nil { item[0] = Array(firstLine.dropFirst(min(4, firstLine.count))) }
            }
            parsed.append(MDListItem(task: task, blocks: parse(item, depth: depth + 1)))
        }
        return MDList(ordered: first.ordered, start: first.start, loose: loose, items: parsed)
    }

    private static func referenceDefinition(_ line: Line) -> (label: String, reference: MDReference)? {
        guard line.count <= 5_120 else { return nil }
        let indent = indent(line)
        guard indent <= 3 else { return nil }
        let content = line[indent...].drop(while: isSpaceOrTab)
        guard content.first == UInt8(ascii: "[") else { return nil }
        let text = string(trimmed(content))
        guard text.hasPrefix("["), let close = text.range(of: "]:") else { return nil }
        let label = MDText.normalizedLabel(String(text[text.index(after: text.startIndex)..<close.lowerBound]))
        guard !label.isEmpty, label.count <= 999, !label.contains("]") else { return nil }
        var rest = Substring(text[close.upperBound...]).drop { $0 == " " }
        var url: String
        if rest.hasPrefix("<"), let end = rest.firstIndex(of: ">") {
            url = String(rest[rest.index(after: rest.startIndex)..<end])
            rest = rest[rest.index(after: end)...]
        } else {
            let token = rest.prefix { $0 != " " }
            guard !token.isEmpty else { return nil }
            url = String(token)
            rest = rest.dropFirst(token.count)
        }
        rest = rest.drop { $0 == " " }
        var title: String?
        if let quote = rest.first, quote == "\"" || quote == "'" || quote == "(" {
            let closing: Character = quote == "(" ? ")" : quote
            guard rest.count >= 2, rest.last == closing else { return nil }
            title = MDText.unescaped(String(rest.dropFirst().dropLast()))
        } else if !rest.isEmpty {
            return nil
        }
        url = MDText.unescaped(url)
        return (label, MDReference(url: url, title: title))
    }
}

struct MDOutput {
    private(set) var html = ""
    private(set) var remaining: Int
    private(set) var exceeded = false

    init(remaining: Int) { self.remaining = remaining }

    static func += (output: inout Self, markup: String) {
        guard output.reserve(markup.utf8.count) else { return }
        output.html += markup
    }

    mutating func escaped(_ text: String) {
        guard !exceeded else { return }
        self += MDText.escape(text)
    }

    private mutating func reserve(_ bytes: Int) -> Bool {
        guard !exceeded, bytes <= remaining else {
            exceeded = true
            return false
        }
        remaining -= bytes
        return true
    }
}

struct MDWriter {
    let inline: MDInlineParser
    let limits: MarkdownLimits
    let headingIDs: [String]
    let fragment: (String) -> String?
    private var nextHeading = 0
    private var diagrams = 0

    init(inline: MDInlineParser, limits: MarkdownLimits, headingIDs: [String], fragment: @escaping (String) -> String?) {
        self.inline = inline
        self.limits = limits
        self.headingIDs = headingIDs
        self.fragment = fragment
    }

    mutating func write(_ block: MDBlock, depth: Int, tight: Bool = false, into html: inout MDOutput) {
        guard !html.exceeded else { return }
        switch block {
        case let .heading(level, text):
            let id = nextHeading < headingIDs.count ? headingIDs[nextHeading] : "h\(nextHeading)"
            nextHeading += 1
            html += "<h\(level) id=\"\(MDText.escape(id))\">"
            inline.render(text, fragment: fragment, into: &html)
            html += "</h\(level)>\n"
        case let .paragraph(text):
            if !tight { html += "<p>" }
            inline.render(text, fragment: fragment, into: &html)
            if !tight { html += "</p>\n" }
        case let .code(info, text):
            writeCode(info: info, text: text, into: &html)
        case let .quote(blocks):
            html += "<blockquote>\n"
            for child in blocks { write(child, depth: depth + 1, into: &html) }
            html += "</blockquote>\n"
        case let .list(list):
            let tag = list.ordered ? "ol" : "ul"
            html += list.ordered && list.start != 1 ? "<ol start=\"\(list.start)\">\n" : "<\(tag)>\n"
            for item in list.items {
                if let checked = item.task {
                    html += "<li class=\"tv-task\"><input type=\"checkbox\" disabled=\"disabled\""
                        + (checked ? " checked=\"checked\"" : "") + "/>"
                } else {
                    html += "<li>"
                }
                for (offset, child) in item.blocks.enumerated() {
                    if offset > 0, !list.loose, case .paragraph = child { html += "<br/>" }
                    write(child, depth: depth + 1, tight: !list.loose, into: &html)
                }
                html += "</li>\n"
            }
            html += "</\(tag)>\n"
        case let .table(table):
            writeTable(table, into: &html)
        case .rule:
            html += "<hr/>\n"
        }
    }

    private mutating func writeCode(info: String, text: String, into html: inout MDOutput) {
        let language = info.split(separator: " ").first.map { $0.prefix(64).lowercased() } ?? ""
        if language == "mermaid" {
            if let svg = MermaidRenderer.render(text, diagramIndex: diagrams) {
                diagrams += 1
                html += "<figure class=\"tv-mermaid\">"
                html += svg
                html += "</figure>\n"
                return
            }
        }
        let cls = language.isEmpty ? "" : " class=\"language-\(MDText.escape(language))\""
        html += "<pre class=\"tv-code\"><code\(cls)>"
        if let spec = SyntaxHighlighter.language(named: language), text.utf8.count <= limits.maxHighlightedBytes {
            SyntaxHighlighter.highlight(text, language: spec, into: &html)
        } else {
            html.escaped(text)
        }
        html += "</code></pre>\n"
    }

    private func writeTable(_ table: MDTable, into html: inout MDOutput) {
        func cell(_ tag: String, _ text: String, _ alignment: MDAlignment, into output: inout MDOutput) {
            let cls: String
            switch alignment {
            case .none: cls = ""
            case .left: cls = " class=\"tv-left\""
            case .center: cls = " class=\"tv-center\""
            case .right: cls = " class=\"tv-right\""
            }
            output += "<\(tag)\(cls)>"
            self.inline.render(text, fragment: self.fragment, into: &output)
            output += "</\(tag)>"
        }
        html += "<table>\n<thead><tr>"
        for (offset, text) in table.header.enumerated() { cell("th", text, table.alignments[offset], into: &html) }
        html += "</tr></thead>\n"
        if !table.rows.isEmpty {
            html += "<tbody>\n"
            for row in table.rows {
                html += "<tr>"
                guard !html.exceeded else { return }
                for (offset, text) in row.enumerated() { cell("td", text, table.alignments[offset], into: &html) }
                html += "</tr>\n"
            }
            html += "</tbody>\n"
        }
        html += "</table>\n"
    }
}

struct MDSlugger {
    private var seen: Set<String> = []
    private var nextSuffix: [String: Int] = [:]

    mutating func slug(_ title: String) -> String {
        var base = ""
        for scalar in title.lowercased().unicodeScalars {
            if scalar == " " {
                base.append("-")
            } else if scalar == "-" || scalar == "_" || CharacterSet.alphanumerics.contains(scalar) {
                base.unicodeScalars.append(scalar)
            }
        }
        if base.isEmpty { base = "section" }
        if base.count > 120 { base = String(base.prefix(120)) }
        if seen.insert(base).inserted {
            return base
        }
        var suffix = nextSuffix[base] ?? 1
        while true {
            let candidate = "\(base)-\(suffix)"
            suffix += 1
            if seen.insert(candidate).inserted {
                nextSuffix[base] = suffix
                return candidate
            }
        }
    }
}

enum MDText {
    static func string<C: Collection>(_ scalars: C) -> String where C.Element == Unicode.Scalar {
        String(unsafeUninitializedCapacity: scalars.count * 4) { buffer in
            var count = 0
            for scalar in scalars {
                let value = scalar.value
                switch value {
                case 0..<0x80:
                    buffer[count] = UInt8(value)
                    count += 1
                case 0..<0x800:
                    buffer[count] = UInt8(0xC0 | value >> 6)
                    buffer[count + 1] = UInt8(0x80 | value & 0x3F)
                    count += 2
                case 0..<0x10000:
                    buffer[count] = UInt8(0xE0 | value >> 12)
                    buffer[count + 1] = UInt8(0x80 | value >> 6 & 0x3F)
                    buffer[count + 2] = UInt8(0x80 | value & 0x3F)
                    count += 3
                default:
                    buffer[count] = UInt8(0xF0 | value >> 18)
                    buffer[count + 1] = UInt8(0x80 | value >> 12 & 0x3F)
                    buffer[count + 2] = UInt8(0x80 | value >> 6 & 0x3F)
                    buffer[count + 3] = UInt8(0x80 | value & 0x3F)
                    count += 4
                }
            }
            return count
        }
    }

    static func escape(_ text: String) -> String {
        guard text.utf8.contains(where: needsEscape) else { return text }
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&#39;"
            default:
                switch scalar.value {
                case 0x09, 0x0A, 0x0D: result.unicodeScalars.append(scalar)
                case 0x00...0x1F, 0xFFFE, 0xFFFF: continue
                default: result.unicodeScalars.append(scalar)
                }
            }
        }
        return result
    }

    // 0xEF leads every encoding of U+FFFE and U+FFFF.
    private static func needsEscape(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x09, 0x0A, 0x0D: return false
        case 0x00...0x1F, UInt8(ascii: "&"), UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "\""), UInt8(ascii: "'"), 0xEF:
            return true
        default: return false
        }
    }

    static func encodeFragment(_ fragment: String) -> String {
        var result = ""
        for scalar in fragment.unicodeScalars {
            switch scalar {
            case "%", " ", "\"", "<", ">", "#", "\\", "^", "`", "{", "|", "}":
                for byte in String(scalar).utf8 { result += String(format: "%%%02X", byte) }
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func normalizedLabel(_ label: String) -> String {
        label.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func isASCIIPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x21...0x2F, 0x3A...0x40, 0x5B...0x60, 0x7B...0x7E: return true
        default: return false
        }
    }

    static func unescaped(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var result = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "\\", index + 1 < scalars.count, isASCIIPunctuation(scalars[index + 1]) {
                result.append(scalars[index + 1])
                index += 2
            } else if scalar == "&", let (decoded, length) = entity(scalars, at: index) {
                result.append(contentsOf: decoded.unicodeScalars)
                index += length
            } else {
                result.append(scalar)
                index += 1
            }
        }
        return String(result)
    }

    private static let entities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}", "copy": "©", "reg": "®",
        "trade": "™", "hellip": "…", "mdash": "—", "ndash": "–", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”",
        "laquo": "«", "raquo": "»", "middot": "·", "bull": "•", "deg": "°", "times": "×", "divide": "÷", "larr": "←",
        "rarr": "→", "uarr": "↑", "darr": "↓", "harr": "↔", "check": "✓", "euro": "€", "yen": "¥", "pound": "£",
        "sect": "§", "para": "¶", "plusmn": "±", "frac12": "½", "le": "≤", "ge": "≥", "ne": "≠", "infin": "∞",
    ]

    static func entity(_ scalars: [Unicode.Scalar], at index: Int) -> (String, Int)? {
        var end = index + 1
        while end < scalars.count, end - index <= 32, scalars[end] != ";" {
            let value = scalars[end].value
            guard (0x30...0x39).contains(value) || (0x41...0x5A).contains(value) || (0x61...0x7A).contains(value)
                    || scalars[end] == "#" else { return nil }
            end += 1
        }
        guard end < scalars.count, scalars[end] == ";", end > index + 1 else { return nil }
        let name = string(scalars[(index + 1)..<end])
        if name.hasPrefix("#") {
            let digits = name.dropFirst()
            let value = digits.first == "x" || digits.first == "X" ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
            guard let value, value != 0, let scalar = Unicode.Scalar(value) else { return ("\u{FFFD}", end - index + 1) }
            return (String(scalar), end - index + 1)
        }
        guard let decoded = entities[name] else { return nil }
        return (decoded, end - index + 1)
    }
}
