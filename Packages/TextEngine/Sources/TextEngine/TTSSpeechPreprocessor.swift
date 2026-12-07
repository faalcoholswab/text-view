import Foundation

public enum TTSSpeechPreprocessor {
    public static let maxPronunciationRules = 64
    public static let maxSourceLength = 80
    public static let maxSpokenLength = 160

    public struct Rule: Codable, Sendable, Hashable {
        public var source: String
        public var spoken: String
        public var caseSensitive: Bool
        public var isEnabled: Bool

        public init(source: String, spoken: String, caseSensitive: Bool = false, isEnabled: Bool = true) {
            self.source = source
            self.spoken = spoken
            self.caseSensitive = caseSensitive
            self.isEnabled = isEnabled
        }
    }

    public struct Options: Sendable, Hashable {
        public var skipParentheses: Bool
        public var skipSquareBrackets: Bool
        public var skipCJKBrackets: Bool
        public var maxSkippedBracketSpanUTF16: Int
        public var pronunciationRules: [Rule] {
            didSet { pronunciationRules = Self.validatedRules(pronunciationRules) }
        }

        public init(
            skipParentheses: Bool = false, skipSquareBrackets: Bool = false, skipCJKBrackets: Bool = false,
            maxSkippedBracketSpanUTF16: Int = 240, pronunciationRules: [Rule] = []
        ) {
            self.skipParentheses = skipParentheses
            self.skipSquareBrackets = skipSquareBrackets
            self.skipCJKBrackets = skipCJKBrackets
            self.maxSkippedBracketSpanUTF16 = maxSkippedBracketSpanUTF16
            self.pronunciationRules = Self.validatedRules(pronunciationRules)
        }

        public var isIdentity: Bool {
            !skipsBrackets && !pronunciationRules.contains(where: \.isEnabled)
        }

        fileprivate var skipsBrackets: Bool {
            maxSkippedBracketSpanUTF16 >= 2 && (skipParentheses || skipSquareBrackets || skipCJKBrackets)
        }

        private static func validatedRules(_ rules: [Rule]) -> [Rule] {
            rules.prefix(maxPronunciationRules).filter {
                !$0.source.isEmpty && $0.source.utf16.count <= maxSourceLength && $0.spoken.utf16.count <= maxSpokenLength
            }
        }
    }

    public struct UTF16Range: Sendable, Equatable, Hashable {
        public let location: Int
        public let length: Int

        public init(location: Int, length: Int) {
            self.location = location
            self.length = length
        }
    }

    public struct SegmentMap: Sendable, Equatable {
        public let spokenStart: Int
        public let spokenEnd: Int
        public let sourceStart: Int
        public let sourceEnd: Int
        fileprivate let isVerbatim: Bool

        fileprivate func sourceRange(for spoken: Range<Int>) -> Range<Int> {
            if !isVerbatim { return sourceStart..<sourceEnd }
            let lower = sourceStart + (spoken.lowerBound - spokenStart)
            return lower..<(lower + spoken.count)
        }
    }

    public struct Result: Sendable, Equatable {
        public let spokenText: String
        public let sourceUTF16Length: Int
        public let segments: [SegmentMap]
        public let skippedBracketCount: Int
        public let appliedReplacementCount: Int

        public func sourceRange(forSpokenRange range: UTF16Range) -> UTF16Range? {
            guard let spokenLength = segments.last?.spokenEnd,
                  range.location >= 0, range.location < spokenLength, range.length > 0 else { return nil }

            let end = range.location + min(range.length, spokenLength - range.location)
            let source = sourceBounds(for: range.location..<end)
            return UTF16Range(location: source.lowerBound, length: source.count)
        }

        fileprivate func sourceBounds(for spoken: Range<Int>) -> Range<Int> {
            let first = segments[segmentIndex(containing: spoken.lowerBound, in: segments)]
            let last = segments[segmentIndex(containing: spoken.upperBound - 1, in: segments)]
            let start = first.sourceRange(for: spoken.lowerBound..<min(first.spokenEnd, spoken.upperBound)).lowerBound
            let end = last.sourceRange(for: max(last.spokenStart, spoken.lowerBound)..<spoken.upperBound).upperBound
            return start..<end
        }
    }

    public static func process(_ input: String, options: Options) -> Result {
        let sourceLength = input.utf16.count
        if options.isIdentity || sourceLength == 0 {
            let segments = sourceLength == 0 ? [] : [
                SegmentMap(spokenStart: 0, spokenEnd: sourceLength, sourceStart: 0, sourceEnd: sourceLength, isVerbatim: true)
            ]
            return Result(spokenText: input, sourceUTF16Length: sourceLength, segments: segments,
                          skippedBracketCount: 0, appliedReplacementCount: 0)
        }

        let sourceUnits = Array(input.utf16)
        let (base, skipped) = removingBrackets(from: sourceUnits, options: options)
        let initial = base.result(sourceLength: sourceLength, skipped: skipped, replaced: 0)
        let rules = options.pronunciationRules.filter(\.isEnabled)
        if rules.isEmpty || base.units.isEmpty { return initial }
        return applying(rules, to: base, initial: initial)
    }

    private static let maxBracketDepth = 8

    private static func removingBrackets(from units: [UInt16], options: Options) -> (MappedText, Int) {
        var output = MappedText()
        guard options.skipsBrackets else {
            output.append(units, source: units.indices, isVerbatim: true)
            return (output, 0)
        }

        var closers: [UInt16: UInt16] = [:]
        for (enabled, openings, closings) in [
            (options.skipParentheses, "(（", ")）"),
            (options.skipSquareBrackets, "[{", "]}"),
            (options.skipCJKBrackets, "【《〈", "】》〉")
        ] where enabled {
            for (open, close) in zip(openings.utf16, closings.utf16) { closers[open] = close }
        }

        var expectedClosers: [UInt16] = []
        var outerStart = 0
        var tooDeep = false
        var removed: [Range<Int>] = []
        var skipped = 0
        for (index, unit) in units.enumerated() {
            if unit == 10, index > 0,
               units[index - 1] == 10 || (index > 1 && units[index - 1] == 13 && units[index - 2] == 10) {
                expectedClosers.removeAll(keepingCapacity: true)
            } else if let closer = closers[unit] {
                if expectedClosers.isEmpty {
                    outerStart = index
                    tooDeep = false
                }
                expectedClosers.append(closer)
                if expectedClosers.count > maxBracketDepth { tooDeep = true }
            } else if expectedClosers.last == unit {
                expectedClosers.removeLast()
                let end = index + 1
                if expectedClosers.isEmpty, !tooDeep, end - outerStart <= options.maxSkippedBracketSpanUTF16 {
                    if let last = removed.last, last.upperBound == outerStart {
                        removed[removed.count - 1] = last.lowerBound..<end
                    } else {
                        removed.append(outerStart..<end)
                    }
                    skipped += 1
                }
            }
        }

        var cursor = 0
        for span in removed {
            let prefix = cursor..<span.lowerBound
            output.append(units[prefix], source: prefix, isVerbatim: true)
            if span.lowerBound > 0, span.upperBound < units.count,
               isASCIIAlphanumeric(units[span.lowerBound - 1]), isASCIIAlphanumeric(units[span.upperBound]) {
                output.append([32], source: span, isVerbatim: false)
            }
            cursor = span.upperBound
        }
        let suffix = cursor..<units.count
        output.append(units[suffix], source: suffix, isVerbatim: true)
        return (output, skipped)
    }

    private static func isASCIIAlphanumeric(_ unit: UInt16) -> Bool {
        (48...57).contains(unit) || (65...90).contains(unit) || (97...122).contains(unit)
    }

    private static func applying(_ rules: [Rule], to base: MappedText, initial: Result) -> Result {
        let text = initial.spokenText as NSString
        func nextMatch(for rule: Rule, from start: Int) -> NSRange? {
            let options: NSString.CompareOptions = rule.caseSensitive ? [.literal] : [.literal, .caseInsensitive]
            let range = text.range(of: rule.source, options: options,
                                   range: NSRange(location: start, length: text.length - start))
            return range.location == NSNotFound ? nil : range
        }

        var matches = rules.map { nextMatch(for: $0, from: 0) }
        var output = MappedText()
        var cursor = 0
        var count = 0
        while let chosen = matches.enumerated().compactMap({ index, match in match.map { (index, $0) } })
            .min(by: { ($0.1.location, $0.0) < ($1.1.location, $1.0) }) {
            let (ruleIndex, match) = chosen
            output.append(from: base, range: cursor..<match.location)
            cursor = match.location + match.length
            output.append(rules[ruleIndex].spoken.utf16, source: initial.sourceBounds(for: match.location..<cursor),
                          isVerbatim: false)
            count += 1
            for index in matches.indices where (matches[index]?.location ?? cursor) < cursor {
                matches[index] = nextMatch(for: rules[index], from: cursor)
            }
        }
        if count == 0 { return initial }
        output.append(from: base, range: cursor..<base.units.count)
        return output.result(sourceLength: initial.sourceUTF16Length, skipped: initial.skippedBracketCount, replaced: count)
    }

    private static func segmentIndex(containing position: Int, in segments: [SegmentMap]) -> Int {
        var lower = 0
        var upper = segments.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if segments[middle].spokenEnd <= position { lower = middle + 1 } else { upper = middle }
        }
        return lower
    }

    private struct MappedText {
        var units: [UInt16] = []
        var segments: [SegmentMap] = []

        mutating func append(_ added: some Collection<UInt16>, source: Range<Int>, isVerbatim: Bool) {
            guard !added.isEmpty else { return }
            let start = units.count
            units.append(contentsOf: added)
            if isVerbatim, let last = segments.last, last.isVerbatim, last.sourceEnd == source.lowerBound {
                segments[segments.count - 1] = SegmentMap(
                    spokenStart: last.spokenStart, spokenEnd: units.count,
                    sourceStart: last.sourceStart, sourceEnd: source.upperBound, isVerbatim: true
                )
            } else {
                segments.append(SegmentMap(spokenStart: start, spokenEnd: units.count,
                                           sourceStart: source.lowerBound, sourceEnd: source.upperBound,
                                           isVerbatim: isVerbatim))
            }
        }

        mutating func append(from base: MappedText, range: Range<Int>) {
            guard !range.isEmpty else { return }
            var cursor = range.lowerBound
            var index = segmentIndex(containing: cursor, in: base.segments)
            while cursor < range.upperBound {
                let segment = base.segments[index]
                let overlap = cursor..<min(segment.spokenEnd, range.upperBound)
                append(base.units[overlap], source: segment.sourceRange(for: overlap), isVerbatim: segment.isVerbatim)
                cursor = overlap.upperBound
                index += 1
            }
        }

        func result(sourceLength: Int, skipped: Int, replaced: Int) -> Result {
            Result(spokenText: String(decoding: units, as: UTF16.self), sourceUTF16Length: sourceLength,
                   segments: segments, skippedBracketCount: skipped, appliedReplacementCount: replaced)
        }
    }
}
