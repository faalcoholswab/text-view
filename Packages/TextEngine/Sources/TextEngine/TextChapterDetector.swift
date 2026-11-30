import Foundation

public struct TextChapter: Identifiable, Sendable, Hashable, Codable {
    public let title: String
    /// Absolute offset at the start of the source line, after any BOM.
    public let byteOffset: UInt64
    /// Zero for numbered or decorated headings, or the Markdown level minus one.
    public let depth: Int
    public var id: UInt64 { byteOffset }
}

/// One detection pass: the chapters, and the `re:` rules it stopped using because they were too slow.
public struct TextChapterDetection: Sendable, Hashable, Codable {
    public let chapters: [TextChapter]
    /// Dropped rules as entered, `re:` included, in rule order.
    public let slowRules: [String]

    public init(chapters: [TextChapter], slowRules: [String]) {
        self.chapters = chapters
        self.slowRules = slowRules
    }
}

public struct TextChapterRules: Sendable, Hashable {
    public static let none = Self(parsing: "")
    /// Time one `re:` rule may spend over a whole scan before the scan drops it, on top of
    /// `defaultRegexLineAllowance` for every line it was tried on.
    public static let defaultRegexScanBudget: Duration = .milliseconds(250)
    /// Extra scan time a `re:` rule earns per line it is tried on. A fixed budget alone dropped
    /// ordinary rules part way through long novels (hundreds of thousands of short lines at a few
    /// microseconds each, measured on the wall clock while the paginator also runs); a rule is now
    /// dropped only when it costs well above that on average, as a backtracking pattern that hits
    /// the 5 ms per-line cap does within a few hundred lines.
    public static let defaultRegexLineAllowance: Duration = .microseconds(40)

    private struct UserRegex: Sendable, Hashable {
        let entry: String
        let regex: NSRegularExpression
    }

    private let prefixes: [String]
    private let regexes: [UserRegex]

    /// Commas and newlines separate entries. Plain entries match case-insensitive
    /// prefixes; `re:` entries search the trimmed line using ICU regex syntax.
    /// Empty entries and invalid patterns are ignored.
    public init(parsing raw: String) {
        var prefixes: [String] = []
        var regexes: [UserRegex] = []
        for entry in Self.entries(in: raw) {
            if entry.hasPrefix("re:") {
                if let regex = try? NSRegularExpression(pattern: String(entry.dropFirst(3))) {
                    regexes.append(UserRegex(entry: entry, regex: regex))
                }
            } else {
                prefixes.append(entry)
            }
        }
        self.prefixes = prefixes
        self.regexes = regexes
        prefixHeads = prefixes.map { prefix in
            prefix.utf8.first.flatMap { byte in
                (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
                    ? Self.asciiLowercased(byte) : nil
            }
        }
    }

    /// Each prefix's first unit when it is an ASCII letter or digit, lowercased.
    private let prefixHeads: [UInt8?]

    private static func asciiLowercased(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
    }

    /// The entries `init(parsing:)` reads from `raw`, trimmed, with `re:` directly before its pattern.
    public static func entries(in raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "," || $0.isNewline }).compactMap { fragment in
            let entry = fragment.trimmingCharacters(in: .whitespaces)
            guard entry.hasPrefix("re:") else { return entry.isEmpty ? nil : entry }
            let pattern = entry.dropFirst(3).trimmingCharacters(in: .whitespaces)
            return pattern.isEmpty ? nil : "re:" + pattern
        }
    }

    /// Time each `re:` rule has used in one scan. A rule over its limit (`limit` plus `lineAllowance`
    /// for each line it was tried on) is skipped for the rest of that scan, so a slow pattern costs
    /// a bounded time per line on average rather than up to 5 ms per line.
    final class Budget {
        let limit: Duration
        let lineAllowance: Duration
        fileprivate var spent: [Duration]
        fileprivate var tried: [Int]
        fileprivate var dropped: [Bool]

        init(rules: TextChapterRules, limit: Duration, lineAllowance: Duration = .zero) {
            self.limit = limit
            self.lineAllowance = lineAllowance
            spent = Array(repeating: .zero, count: rules.regexes.count)
            tried = Array(repeating: 0, count: rules.regexes.count)
            dropped = Array(repeating: false, count: rules.regexes.count)
        }

        fileprivate func allowance(_ index: Int) -> Duration {
            limit + lineAllowance * tried[index]
        }
    }

    var isEmpty: Bool { prefixes.isEmpty && regexes.isEmpty }

    func droppedRules(in budget: Budget) -> [String] {
        zip(regexes, budget.dropped).compactMap { $1 ? $0.entry : nil }
    }

    /// The detector checks the UTF-16 line cap before evaluating user rules.
    fileprivate func matches(_ line: String, range: NSRange, budget: Budget?) -> Bool {
        // A printable ASCII first unit only ever matches its own letter, either case, and a line
        // starting with a Hangul syllable or a CJK ideograph (0 here) matches no ASCII head.
        let head: UInt8? = line.unicodeScalars.first.flatMap { scalar in
            switch scalar.value {
            case 0x21...0x7E: return Self.asciiLowercased(UInt8(scalar.value))
            case 0xAC00...0xD7A3, 0x4E00...0x9FFF: return 0
            default: return nil
            }
        }
        for (prefix, prefixHead) in zip(prefixes, prefixHeads) {
            if let head, let prefixHead, head != prefixHead { continue }
            if line.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil { return true }
        }
        guard !regexes.isEmpty else { return false }

        let clock = ContinuousClock()
        for (index, rule) in regexes.enumerated() {
            if let budget, budget.dropped[index] { continue }
            // Short inputs can still backtrack heavily. Stop cooperatively
            // at Foundation's progress callbacks, including on cancellation.
            let start = clock.now
            var deadline = start + .milliseconds(5)
            if let budget {
                budget.tried[index] += 1
                deadline = min(deadline, start + (budget.allowance(index) - budget.spent[index]))
            }
            var matched = false
            rule.regex.enumerateMatches(in: line, options: .reportProgress, range: range) { result, _, stop in
                matched = result != nil
                if matched || Task.isCancelled || clock.now >= deadline {
                    stop.pointee = true
                }
            }
            if let budget {
                budget.spent[index] += clock.now - start
                if budget.spent[index] >= budget.allowance(index) { budget.dropped[index] = true }
            }
            if matched { return true }
            if Task.isCancelled { return false }
        }
        return false
    }
}

public enum TextChapterDetector {
    private static let maxLineUnits = 120
    private static let quotes = Set("\"'“”‘’«»‹›「」『』〈〉《》―—")
    private static let sentenceEnd = Set(".!?。！？…")
    private static let titleDelimiters = Set(".:：-–—、")
    private static let continuationPunctuation = Set(",;:，、；：)]}）")
    struct Heading {
        enum Layout { case explicit, compact, needsBlank }
        let title: String
        var depth = 0
        var layout: Layout = .explicit
    }
    private static let ordinal = #"(?:[0-9０-９]{1,6}|[零〇一二兩两三四五六七八九十百千萬万]{1,10})"#
    private static let word = #"(?:zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|eleventh|twelfth|thirteenth|fourteenth|fifteenth|sixteenth|seventeenth|eighteenth|nineteenth|twentieth|thirtieth|fortieth|fiftieth|sixtieth|seventieth|eightieth|ninetieth|hundredth|thousandth)"#
    private static let headingBoundary = #"(?=$|[\s.:：\-–—、])"#

    private enum OrdinalMarker: String {
        case unmarked = "", hangul = "제", han = "第"
    }

    // Index units by what they count, and require a marker for units commonly used as prose counters.
    private static let unitMarkers: [Unicode.Scalar: Set<OrdinalMarker>] = [
        // Episodes and installments
        "화": [.unmarked, .hangul], "회": [.hangul], "편": [.hangul],
        "話": [.han], "话": [.han], "回": [.han],
        // Chapters and sections
        "장": [.unmarked, .hangul], "절": [.hangul],
        "章": [.han], "節": [.han], "节": [.han],
        // Volumes, parts, and acts
        "권": [.hangul], "부": [.hangul], "막": [.hangul],
        "卷": [.han], "巻": [.han], "部": [.han],
    ]
    private static let unitHeading = try! NSRegularExpression(
        pattern: #"^(?:([제第])\s*)?"# + ordinal + #"\s*(.)"# + headingBoundary
    )

    private static func unitHeadingPrefix(in line: String, range: NSRange) -> Range<String.Index>? {
        guard let match = unitHeading.firstMatch(in: line, range: range),
              let unitRange = Range(match.range(at: 2), in: line),
              let unit = line[unitRange].unicodeScalars.first else { return nil }
        let marker = Range(match.range(at: 1), in: line)
            .flatMap { OrdinalMarker(rawValue: String(line[$0])) } ?? .unmarked
        guard unitMarkers[unit]?.contains(marker) == true else { return nil }
        return Range(match.range, in: line)
    }

    private static let englishOrBracketed = try! NSRegularExpression(
        pattern: #"^(?:\[\s*"# + ordinal + #"\s*화\s*\]|"#
            + #"((?:(?:ep|ch|vol)(?:\.\s*|\s+)|episode\s+)[0-9０-９]{1,6}|(?:chapter|part|book)\s+"#
            + #"(?:[0-9]{1,6}(?:st|nd|rd|th)?|[ivxlcdm]{1,10}|"#
            + word + #"(?:[ -](?:and[ -])?"# + word + #"){0,5})))"# + headingBoundary,
        options: [.caseInsensitive]
    )
    private static let special = try! NSRegularExpression(
        pattern: #"^(?:(?:prologue|epilogue)(?=$|\s*[:：.\-–—])|(?:외전|번외|프롤로그|에필로그)"#
            + headingBoundary + ")", options: [.caseInsensitive]
    )
    private static let markdown = try! NSRegularExpression(pattern: #"^(#{1,6})[ \t]+(.+?)(?:[ \t]+#+)?$"#)
    private static let decorated = try! NSRegularExpression(pattern: #"^={3,}\s*([^=].*?)\s*={3,}$"#)

    /// Streams one snapshot with bounded line buffering. Pass the viewer's
    /// encoding when chapter offsets must match an already-open document.
    /// Cancellation throws without publishing partial results.
    public static func detect(
        fileURL: URL, encodingOverride: TextEncodingKind? = nil,
        chunkSize: Int = FileTextChunkLoader.defaultChunkSize,
        rules: TextChapterRules = .none
    ) async throws -> [TextChapter] {
        try await detection(fileURL: fileURL, encodingOverride: encodingOverride, chunkSize: chunkSize, rules: rules)
            .chapters
    }

    /// Like `detect`, and also names the `re:` rules dropped after using `regexBudget` of time in
    /// this scan plus `regexLineAllowance` for each line they were tried on; chapters they matched
    /// before that stay in the result.
    public static func detection(
        fileURL: URL, encodingOverride: TextEncodingKind? = nil,
        chunkSize: Int = FileTextChunkLoader.defaultChunkSize,
        rules: TextChapterRules = .none,
        regexBudget: Duration = TextChapterRules.defaultRegexScanBudget,
        regexLineAllowance: Duration = TextChapterRules.defaultRegexLineAllowance
    ) async throws -> TextChapterDetection {
        let loader = try FileTextChunkLoader(fileURL: fileURL, encodingOverride: encodingOverride, chunkSize: chunkSize)
        let budget = TextChapterRules.Budget(rules: rules, limit: regexBudget, lineAllowance: regexLineAllowance)
        do {
            let chapters = try await scan(loader, rules: rules, budget: budget)
            await loader.close()
            try Task.checkCancellation()
            return TextChapterDetection(chapters: chapters, slowRules: rules.droppedRules(in: budget))
        } catch {
            await loader.close()
            throw error
        }
    }

    private static func scan(
        _ loader: FileTextChunkLoader, rules: TextChapterRules, budget: TextChapterRules.Budget
    ) async throws -> [TextChapter] {
        var chunk = try await loader.chunk(at: 0)
        var chapters: [TextChapter] = []
        var line: [UInt16] = []
        var lineOffset = chunk.byteRange.lowerBound
        var overlong = false
        var previousBlank = true
        var pending: (heading: Heading, offset: UInt64, precededByBlank: Bool)?
        var trailingCR = false

        func append(_ units: ArraySlice<UInt16>) {
            guard !overlong else { return }
            let available = maxLineUnits - line.count
            line.append(contentsOf: units.prefix(available))
            overlong = units.count > available
        }

        func resolvePending(followedByBlank: Bool, continuesSentence: Bool) {
            guard let pending else { return }
            let heading = pending.heading
            if heading.layout == .explicit || (!continuesSentence
                && (heading.layout == .compact || pending.precededByBlank || followedByBlank)) {
                chapters.append(TextChapter(title: heading.title, byteOffset: pending.offset, depth: heading.depth))
            }
        }

        let anyRules = !rules.isEmpty
        func finishLine(nextOffset: UInt64) {
            let isBlank: Bool
            let mayBeHeading: Bool
            if let start = simpleStart(of: line) {
                isBlank = false
                resolvePending(followedByBlank: false, continuesSentence: start.continuesSentence)
                mayBeHeading = anyRules || mayStartBuiltInHeading(start.scalar)
            } else {
                let first = TextUnits.string(line).first { !$0.isWhitespace }
                isBlank = first == nil && !overlong
                let continuesSentence = first.map { $0.isLowercase || continuationPunctuation.contains($0) } ?? false
                resolvePending(followedByBlank: isBlank, continuesSentence: continuesSentence)
                mayBeHeading = true
            }
            if mayBeHeading, !overlong, !isBlank,
               let heading = heading(in: TextUnits.string(line), rules: rules, budget: budget) {
                pending = (heading, lineOffset, previousBlank)
            } else {
                pending = nil
            }
            previousBlank = isBlank
            line.removeAll(keepingCapacity: true)
            overlong = false
            lineOffset = nextOffset
        }

        while !chunk.byteRange.isEmpty {
            try Task.checkCancellation()
            let units = TextUnits.utf16(chunk.text)
            var cursor = 0
            var starts = chunk.lineStarts.dropFirst()
            if trailingCR, units.first == 0x0A {
                // A split CRLF advances the byte offset, not the blank-line context.
                cursor = 1
                lineOffset = starts.first?.byteOffset ?? chunk.byteRange.upperBound
                starts = starts.dropFirst()
            }
            for (index, start) in starts.enumerated() {
                if index.isMultiple(of: 1024) { try Task.checkCancellation() }
                append(units[cursor..<start.utf16Offset].dropLast(
                    TextLineBreak.width(endingAt: start.utf16Offset, in: units, from: cursor)
                ))
                finishLine(nextOffset: start.byteOffset)
                cursor = start.utf16Offset
            }
            let tailBreak = TextLineBreak.width(endingAt: units.count, in: units, from: cursor)
            append(units[cursor..<(units.count - tailBreak)])
            if tailBreak > 0 {
                finishLine(nextOffset: chunk.byteRange.upperBound)
            }
            trailingCR = units.last == 0x0D
            guard let next = try await loader.chunk(after: chunk) else { break }
            chunk = next
        }
        if !line.isEmpty || overlong { finishLine(nextOffset: chunk.byteRange.upperBound) }
        resolvePending(followedByBlank: true, continuesSentence: false)
        return chapters
    }

    /// Whether a trimmed line starting with this scalar can match a built-in heading pattern
    /// (Markdown, decorated, numbered or special). Every pattern is anchored at the start, and the
    /// case-insensitive ones begin with ASCII letters no other scalar case-folds to.
    private static func mayStartBuiltInHeading(_ value: UInt32) -> Bool {
        switch value {
        case 0x23, 0x3D, 0x5B, 0x30...0x39, 0xFF10...0xFF19: return true
        case 0x42, 0x43, 0x45, 0x50, 0x56, 0x62, 0x63, 0x65, 0x70, 0x76: return true
        default: return headingStartScalars.contains(value)
        }
    }
    private static let headingStartScalars = Set("제第외번프에零〇一二兩两三四五六七八九十百千萬万".unicodeScalars.map(\.value))

    /// The first non-whitespace unit of `line` and whether it continues a sentence, when that unit
    /// follows only spaces and tabs and is a one-scalar Character that is printable ASCII or a
    /// Hangul syllable. Nil when Character rules must decide.
    private static func simpleStart(of line: [UInt16]) -> (scalar: UInt32, continuesSentence: Bool)? {
        var index = 0
        while index < line.count, line[index] == 0x20 || line[index] == 0x09 { index += 1 }
        guard index < line.count else { return nil }
        let unit = line[index]
        let isASCII = (0x21...0x7E).contains(unit)
        guard isASCII || (0xAC00...0xD7A3).contains(unit) else { return nil }
        // No scalar below U+0300 or Hangul syllable extends the Character before it.
        if index + 1 < line.count {
            let next = line[index + 1]
            guard next < 0x300 || (0xAC00...0xD7A3).contains(next) else { return nil }
        }
        switch unit {
        case 0x61...0x7A, 0x2C, 0x3B, 0x3A, 0x29, 0x5D, 0x7D: return (UInt32(unit), true)
        default: return (UInt32(unit), false)
        }
    }

    private static let whitespaces = CharacterSet.whitespaces
    private static let asciiWhitespaces = (0..<128).map { whitespaces.contains(Unicode.Scalar(UInt8($0))) }

    /// `raw.trimmingCharacters(in: .whitespaces)`, without bridging lines that need no trimming.
    private static func trimmingWhitespaces(_ raw: String) -> String {
        func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
            scalar.value < 0x80 ? asciiWhitespaces[Int(scalar.value)] : whitespaces.contains(scalar)
        }
        let scalars = raw.unicodeScalars
        var start = scalars.startIndex
        var end = scalars.endIndex
        while start < end, isWhitespace(scalars[start]) { start = scalars.index(after: start) }
        while start < end {
            let before = scalars.index(before: end)
            guard isWhitespace(scalars[before]) else { break }
            end = before
        }
        if start == scalars.startIndex && end == scalars.endIndex { return raw }
        return String(scalars[start..<end])
    }

    /// False only when `heading(in:)` of these units, without rules, is certainly nil: too long, or
    /// not starting (after whitespace) with a scalar a built-in heading can start with.
    static func mayBeBuiltInHeading(_ units: ArraySlice<UInt16>) -> Bool {
        guard units.count <= maxLineUnits else { return false }
        // Whitespace is all in the BMP, and a surrogate cannot start a heading.
        guard let first = units.first(where: { unit in
            unit < 0x80 ? !asciiWhitespaces[Int(unit)] : Unicode.Scalar(unit).map { !whitespaces.contains($0) } ?? true
        }) else { return false }
        return mayStartBuiltInHeading(UInt32(first))
    }

    static func heading(
        in raw: String, rules: TextChapterRules = .none, budget: TextChapterRules.Budget? = nil
    ) -> Heading? {
        // UTF-16 never needs more units than UTF-8 needs bytes; count units only for longer lines.
        guard raw.utf8.count <= maxLineUnits || TextUnits.utf16Count(raw) <= maxLineUnits else { return nil }
        let line = trimmingWhitespaces(raw)
        guard let firstScalar = line.unicodeScalars.first else { return nil }
        let builtIn = mayStartBuiltInHeading(firstScalar.value)
        if !builtIn && rules.isEmpty { return nil }
        guard let first = line.first, !quotes.contains(first),
              !line.unicodeScalars.contains(where: { $0.value == 0xFFFD || ($0.value < 0x20 && $0.value != 0x09) }) else {
            return nil
        }
        let full = NSRange(line.startIndex..<line.endIndex, in: line)
        if first == "#", let match = markdown.firstMatch(in: line, range: full),
           let titleRange = Range(match.range(at: 2), in: line) {
            let title = line[titleRange].trimmingCharacters(in: .whitespaces)
            return title.contains(where: { $0 != "#" && !$0.isWhitespace })
                ? Heading(title: title, depth: match.range(at: 1).length - 1) : nil
        }
        if first == "=", let match = decorated.firstMatch(in: line, range: full),
           let titleRange = Range(match.range(at: 1), in: line) {
            let title = line[titleRange].trimmingCharacters(in: .whitespaces)
            return title.isEmpty ? nil : Heading(title: title)
        }
        if rules.matches(line, range: full, budget: budget) { return Heading(title: line) }
        guard builtIn else { return nil }

        let numberMatch = englishOrBracketed.firstMatch(in: line, range: full)
        guard let prefix = unitHeadingPrefix(in: line, range: full)
                ?? numberMatch.flatMap({ Range($0.range, in: line) })
                ?? special.firstMatch(in: line, range: full).flatMap({ Range($0.range, in: line) }) else { return nil }
        let suffix = line[prefix.upperBound...].trimmingCharacters(in: .whitespaces)
        if let first = suffix.first, let last = suffix.last, !titleDelimiters.contains(first) {
            guard !sentenceEnd.contains(last) else { return nil }
            // After an English ordinal, lowercase text usually continues the
            // sentence. Cased subtitles can still use a delimiter explicitly.
            if let numberMatch, numberMatch.range(at: 1).location != NSNotFound, first.isLowercase { return nil }
            let compact = suffix.count <= 32 && suffix.split(whereSeparator: \.isWhitespace).count <= 5
            return Heading(title: line, layout: compact ? .compact : .needsBlank)
        }
        return Heading(title: line)
    }
}
