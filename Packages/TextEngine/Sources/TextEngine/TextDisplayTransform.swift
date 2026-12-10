import Foundation

public enum TextDisplayTransform {
    public enum BlankLineMode: String, Codable, CaseIterable, Sendable, Hashable {
        case original, collapseExcess, singleBetweenParagraphs, stripAll
    }

    public struct ReplacementRule: Codable, Sendable, Hashable {
        public var pattern: String
        public var replacement: String
        public var isRegex: Bool
        public var caseSensitive: Bool
        public var isEnabled: Bool

        public init(
            pattern: String, replacement: String, isRegex: Bool = false,
            caseSensitive: Bool = true, isEnabled: Bool = true
        ) {
            self.pattern = pattern
            self.replacement = replacement
            self.isRegex = isRegex
            self.caseSensitive = caseSensitive
            self.isEnabled = isEnabled
        }
    }

    public enum RuleValidationError: Error, Sendable, Equatable {
        case emptyPattern
        case patternTooLong(max: Int)
        case patternUTF16TooLong(max: Int)
        case replacementTooLong(max: Int)
        case invalidRegex(String)
        case nestedQuantifierRisk
    }

    public static let maxPatternLength = 200
    public static let maxReplacementLength = 400
    private static let maxPatternUTF16Length = maxPatternLength * 4
    private static let maxReplacementUTF16Length = maxReplacementLength * 4
    public static let maxRules = 64
    public static let maxMatchesPerRule = 2_000
    public static let maxRegexProgressSteps = 4_000
    private static let unanchoredPrefix = "\u{2060}"

    public struct Options: Sendable, Hashable {
        public var blankLineMode: BlankLineMode
        public var trimTrailingWhitespace: Bool
        public var spaceAroundDialogue: Bool
        public var highlightDialogue: Bool
        public var bionicReadingEnabled: Bool
        public var replacementRules: [ReplacementRule]

        public init(
            blankLineMode: BlankLineMode = .original, trimTrailingWhitespace: Bool = false,
            spaceAroundDialogue: Bool = false, highlightDialogue: Bool = false,
            bionicReadingEnabled: Bool = false, replacementRules: [ReplacementRule] = []
        ) {
            self.blankLineMode = blankLineMode
            self.trimTrailingWhitespace = trimTrailingWhitespace
            self.spaceAroundDialogue = spaceAroundDialogue
            self.highlightDialogue = highlightDialogue
            self.bionicReadingEnabled = bionicReadingEnabled
            self.replacementRules = replacementRules
        }

        public var mutatesText: Bool {
            formatsLines || replacementRules.contains { $0.isEnabled && !$0.pattern.isEmpty }
        }

        fileprivate var formatsLines: Bool {
            blankLineMode != .original || trimTrailingWhitespace || spaceAroundDialogue
        }

        public var isIdentity: Bool {
            blankLineMode == .original && !trimTrailingWhitespace && !spaceAroundDialogue
                && !highlightDialogue && !bionicReadingEnabled
                && !replacementRules.prefix(TextDisplayTransform.maxRules).contains(where: \.isEnabled)
        }
    }

    public struct UTF16Span: Sendable, Equatable, Hashable {
        public let location: Int
        public let length: Int
    }

    public struct Output: Sendable, Equatable {
        public let text: String
        public let dialogueSpans: [UTF16Span]
        public let bionicBoldSpans: [UTF16Span]
        public let appliedReplacementCount: Int
        public let skippedInvalidRules: Int
        public let textWasMutated: Bool
    }

    public struct MappedUnits: Sendable, Equatable {
        public let units: [UInt16]
        public let offsets: [UInt64]
        public let navigableCount: Int
        public let appliedReplacementCount: Int
        public let skippedInvalidRules: Int
    }

    // Keep options and input representation fixed across chunks. The final call resolves the unfinished line and clears the state.
    public struct LineFormatState: Equatable, Sendable {
        fileprivate var previousDialogue: Bool?
        fileprivate var previousEnding: [UInt16] = []
        fileprivate var pendingBlank: PendingBlank?
        fileprivate var partialLine: Buffer?

        public init() {}
    }

    public static func apply(
        units: [UInt16], byteOffsets: [UInt64], navigableCount: Int? = nil,
        fallbackByte: UInt64 = 0, anchorBounds: Bool = true, options: Options
    ) -> MappedUnits {
        var state = LineFormatState()
        return apply(
            units: units, byteOffsets: byteOffsets, navigableCount: navigableCount, fallbackByte: fallbackByte,
            anchorBounds: anchorBounds, options: options, lineState: &state
        )
    }

    public static func apply(
        units: [UInt16], byteOffsets: [UInt64], navigableCount: Int? = nil,
        fallbackByte: UInt64 = 0, anchorBounds: Bool = true, options: Options,
        lineState: inout LineFormatState, isFinal: Bool = true
    ) -> MappedUnits {
        guard units.count == byteOffsets.count else {
            return MappedUnits(units: [], offsets: [], navigableCount: 0,
                               appliedReplacementCount: 0, skippedInvalidRules: 0)
        }
        let navigable = min(max(0, navigableCount ?? units.count), units.count)
        guard options.mutatesText else {
            return MappedUnits(units: units, offsets: byteOffsets, navigableCount: navigable,
                               appliedReplacementCount: 0, skippedInvalidRules: 0)
        }
        let (output, applied, skipped) = transform(
            Buffer(units: units, offsets: byteOffsets, navigable: navigable, includesEnd: navigable == units.count),
            fallbackByte: fallbackByte, anchorBounds: anchorBounds, options: options,
            lineState: &lineState, isFinal: isFinal
        )
        return MappedUnits(units: output.units, offsets: output.offsets ?? [], navigableCount: output.navigable,
                           appliedReplacementCount: applied, skippedInvalidRules: skipped)
    }

    public static func validate(_ rule: ReplacementRule) -> Result<Void, RuleValidationError> {
        compiled(rule).map { _ in () }
    }

    public static func apply(to input: String, options: Options) -> Output {
        var state = LineFormatState()
        return apply(to: input, options: options, lineState: &state)
    }

    public static func apply(
        to input: String, options: Options, lineState: inout LineFormatState, isFinal: Bool = true
    ) -> Output {
        if options.isIdentity {
            return Output(text: input, dialogueSpans: [], bionicBoldSpans: [],
                          appliedReplacementCount: 0, skippedInvalidRules: 0, textWasMutated: false)
        }
        let result: (Buffer, Int, Int)
        if options.formatsLines || options.replacementRules.prefix(maxRules).contains(where: \.isEnabled) {
            result = transform(
                Buffer(units: TextUnits.utf16(input)), fallbackByte: 0, anchorBounds: true, options: options,
                lineState: &lineState, isFinal: isFinal
            )
        } else {
            result = (Buffer(), 0, 0)
        }
        let (buffer, applied, skipped) = result
        let text = options.formatsLines || applied > 0 ? TextUnits.string(buffer.units) : input
        let mutated = !text.utf8.elementsEqual(input.utf8)
        return Output(
            text: mutated ? text : input,
            dialogueSpans: options.highlightDialogue ? dialogueSpans(in: text) : [],
            bionicBoldSpans: options.bionicReadingEnabled ? bionicSpans(in: text) : [],
            appliedReplacementCount: applied,
            skippedInvalidRules: skipped,
            textWasMutated: mutated
        )
    }

    fileprivate enum PendingBlank: Equatable, Sendable {
        case emitted
        case deferred(Buffer)
    }

    fileprivate struct Buffer: Equatable, Sendable {
        var units: [UInt16] = []
        var offsets: [UInt64]?
        var navigable = 0
        var includesEnd = true

        func emptyCopy() -> Buffer {
            var result = Buffer(offsets: offsets.map { _ in [] }, includesEnd: includesEnd)
            result.units.reserveCapacity(units.count)
            result.offsets?.reserveCapacity(units.count)
            return result
        }

        func copy(_ range: Range<Int>) -> Buffer {
            Buffer(units: Array(units[range]), offsets: offsets.map { Array($0[range]) },
                   navigable: max(0, min(navigable, range.upperBound) - range.lowerBound), includesEnd: includesEnd)
        }

        func ownsInsertion(at index: Int) -> Bool {
            index < navigable || (index == units.count && includesEnd)
        }

        mutating func append(_ source: Buffer, _ range: Range<Int>) {
            units.append(contentsOf: source.units[range])
            if let sourceOffsets = source.offsets { offsets?.append(contentsOf: sourceOffsets[range]) }
            navigable += max(0, min(source.navigable, range.upperBound) - range.lowerBound)
        }

        mutating func insert(
            _ inserted: some Collection<UInt16>, at index: Int, in source: Buffer, fallbackByte: UInt64
        ) {
            units.append(contentsOf: inserted)
            if let sourceOffsets = source.offsets {
                let anchor = index < sourceOffsets.count ? sourceOffsets[index] : sourceOffsets.last ?? fallbackByte
                let offset = max(anchor, offsets?.last ?? anchor)
                offsets?.append(contentsOf: repeatElement(offset, count: inserted.count))
            }
            if source.ownsInsertion(at: index) { navigable += inserted.count }
        }
    }

    private static func transform(
        _ input: Buffer, fallbackByte: UInt64, anchorBounds: Bool, options: Options,
        lineState: inout LineFormatState, isFinal: Bool
    ) -> (Buffer, Int, Int) {
        var output = input
        var matchText: String?
        var applied = 0
        var skipped = 0
        let inputLength = input.units.count
        let lengthLimit = inputLength + min(max(inputLength, 65_536), Int.max - inputLength)
        let prefix = anchorBounds ? "" : unanchoredPrefix
        let prefixLength = prefix.utf16.count
        var regexProgressAllowance = maxRegexProgressSteps

        let ruleLimit = inputLength == 0 && input.offsets != nil ? 0 : maxRules
        for rule in options.replacementRules.prefix(ruleLimit) where rule.isEnabled {
            guard case .success(let regex) = compiled(rule), !rule.isRegex || regexProgressAllowance > 0 else {
                skipped += 1
                continue
            }
            let text = matchText ?? prefix + TextUnits.string(output.units)
            guard matchText != nil || text.utf16.dropFirst(prefixLength).elementsEqual(output.units) else {
                skipped += 1
                continue
            }
            matchText = text
            let template = replacementParts(rule, captureCount: regex.numberOfCaptureGroups)
            guard let result = replacing(
                in: output, matching: text, prefixLength: prefixLength, using: regex, parts: template,
                lengthLimit: lengthLimit, fallbackByte: fallbackByte,
                progressAllowance: rule.isRegex ? regexProgressAllowance : nil
            ) else {
                regexProgressAllowance = 0
                skipped += 1
                continue
            }
            regexProgressAllowance -= result.progressOverrun
            output = result.output
            if result.count > 0 { matchText = nil }
            applied += result.count
        }
        if options.formatsLines {
            output = formatLines(output, options: options, lengthLimit: lengthLimit, lineState: &lineState, isFinal: isFinal)
        }
        return (output, applied, skipped)
    }

    private static func compiled(_ rule: ReplacementRule) -> Result<NSRegularExpression, RuleValidationError> {
        guard !rule.pattern.isEmpty else { return .failure(.emptyPattern) }
        guard rule.pattern.utf16.dropFirst(maxPatternUTF16Length).isEmpty else {
            return .failure(.patternUTF16TooLong(max: maxPatternUTF16Length))
        }
        guard rule.pattern.dropFirst(maxPatternLength).isEmpty else {
            return .failure(.patternTooLong(max: maxPatternLength))
        }
        guard rule.replacement.utf16.dropFirst(maxReplacementUTF16Length).isEmpty else {
            return .failure(.replacementTooLong(max: maxReplacementUTF16Length))
        }
        var options: NSRegularExpression.Options = rule.caseSensitive ? [] : [.caseInsensitive]
        if !rule.isRegex { options.insert(.ignoreMetacharacters) }
        do {
            let regex = try NSRegularExpression(pattern: rule.pattern, options: options)
            if rule.isRegex, hasNestedQuantifierRisk(rule.pattern) { return .failure(.nestedQuantifierRisk) }
            return .success(regex)
        } catch {
            return .failure(.invalidRegex(error.localizedDescription))
        }
    }

    private struct RegexGroup {
        var freeSpacing = false
        var unsafeToRepeat = false
    }

    private static func hasNestedQuantifierRisk(_ pattern: String) -> Bool {
        let scalars = Array(pattern.unicodeScalars)
        var groups = [RegexGroup()]
        var closedGroupIsUnsafe = false
        var classDepth = 0
        var quoted = false
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            let next: Unicode.Scalar? = index < scalars.count ? scalars[index] : nil
            if quoted {
                if scalar == "\\", next == "E" {
                    quoted = false
                    index += 1
                }
                continue
            }
            if scalar == "\\" {
                if next == "Q" { quoted = true }
                if next != nil { index += 1 }
                closedGroupIsUnsafe = false
                continue
            }
            if scalar == "[" { classDepth += 1 }
            if classDepth > 0 {
                if scalar == "]" { classDepth -= 1 }
                closedGroupIsUnsafe = false
                continue
            }
            let groupIndex = groups.count - 1
            if groups[groupIndex].freeSpacing {
                if scalar.properties.isWhitespace { continue }
                if scalar == "#" {
                    while index < scalars.count, !scalars[index].properties.isWhitespace
                        || (scalars[index] != "\n" && scalars[index] != "\r") { index += 1 }
                    continue
                }
            }
            let wasUnsafe = closedGroupIsUnsafe
            closedGroupIsUnsafe = false
            switch scalar {
            case "(":
                var freeSpacing = groups[groupIndex].freeSpacing
                if next == "?" {
                    index += 1
                    var flagIndex = index
                    var enables = true
                    while flagIndex < scalars.count {
                        let flag = scalars[flagIndex]
                        if flag == "-" { enables = false }
                        else if flag == "x" { freeSpacing = enables }
                        else if !"idmsuw".unicodeScalars.contains(flag) { break }
                        flagIndex += 1
                    }
                    if flagIndex < scalars.count, scalars[flagIndex] == ":" {
                        index = flagIndex + 1
                    } else if flagIndex > index, flagIndex < scalars.count, scalars[flagIndex] == ")" {
                        groups[groupIndex].freeSpacing = freeSpacing
                        index = flagIndex + 1
                        continue
                    }
                }
                groups.append(RegexGroup(freeSpacing: freeSpacing))
            case ")" where groups.count > 1:
                closedGroupIsUnsafe = groups.removeLast().unsafeToRepeat
                if closedGroupIsUnsafe { groups[groups.count - 1].unsafeToRepeat = true }
            case "|":
                groups[groupIndex].unsafeToRepeat = true
            case "*", "+", "?":
                if wasUnsafe { return true }
                groups[groupIndex].unsafeToRepeat = true
            case "{":
                if let end = scalars[index...].firstIndex(of: "}") {
                    let quantifier = scalars[index..<end]
                    let digits = quantifier.filter { ("0"..."9").contains($0) }.drop(while: { $0 == "0" })
                    if quantifier.contains(",") || digits.count > 1 || (digits.first ?? "0") > "1" {
                        if wasUnsafe { return true }
                        groups[groupIndex].unsafeToRepeat = true
                    }
                    index = end + 1
                }
            default:
                break
            }
        }
        return false
    }

    private enum ReplacementPart {
        case text([UInt16])
        case capture(Int)
    }

    private static func replacementParts(_ rule: ReplacementRule, captureCount: Int) -> [ReplacementPart] {
        let units = TextUnits.utf16(String(rule.replacement.prefix(maxReplacementLength)))
        guard rule.isRegex else { return [.text(units)] }
        let digitLimit = String(captureCount).utf8.count
        var parts: [ReplacementPart] = []
        var literal: [UInt16] = []
        var index = 0
        while index < units.count {
            let unit = units[index]
            index += 1
            if unit == 0x5C, index < units.count {
                literal.append(units[index])
                index += 1
            } else if unit == 0x24, index < units.count, (0x30...0x39).contains(units[index]) {
                if !literal.isEmpty {
                    parts.append(.text(literal))
                    literal = []
                }
                var capture = 0
                for _ in 0..<digitLimit {
                    guard index < units.count, (0x30...0x39).contains(units[index]) else { break }
                    capture = capture * 10 + Int(units[index] - 0x30)
                    index += 1
                }
                if capture <= captureCount { parts.append(.capture(capture)) }
            } else {
                literal.append(unit)
            }
        }
        if !literal.isEmpty { parts.append(.text(literal)) }
        return parts
    }

    private static func replacing(
        in source: Buffer, matching text: String, prefixLength: Int, using regex: NSRegularExpression,
        parts: [ReplacementPart], lengthLimit: Int, fallbackByte: UInt64, progressAllowance: Int?
    ) -> (output: Buffer, count: Int, progressOverrun: Int)? {
        let originalLength = source.units.count
        var length = originalLength
        var output: Buffer?
        var cursor = 0
        var seen = 0
        var applied = 0
        var interrupted = false
        var progress = 0
        // ICU reports progress once per attempted start position as well as during backtracking.
        let progressLimit = progressAllowance.map { originalLength + $0 }
        func isScalarBoundary(_ index: Int) -> Bool {
            index == originalLength || !TextBoundaries.isLowSurrogate(source.units[index])
        }
        func local(_ range: NSRange) -> NSRange {
            range.location == NSNotFound ? range : NSRange(location: range.location - prefixLength, length: range.length)
        }
        var matchingOptions: NSRegularExpression.MatchingOptions = progressLimit == nil
            ? [] : [.reportProgress, .reportCompletion]
        if prefixLength > 0 { matchingOptions.insert(.withoutAnchoringBounds) }
        regex.enumerateMatches(
            in: text, options: matchingOptions, range: NSRange(location: prefixLength, length: originalLength)
        ) { match, flags, stop in
            if flags.contains(.progress) { progress += 1 }
            if let progressLimit, progress > progressLimit || flags.contains(.internalError) {
                interrupted = true
                stop.pointee = true
                return
            }
            guard let match else { return }
            seen += 1
            if seen == maxMatchesPerRule { stop.pointee = true }
            let matched = local(match.range)
            let start = matched.location
            let end = NSMaxRange(matched)
            guard isScalarBoundary(start), isScalarBoundary(end) else { return }
            var remaining = lengthLimit - (length - matched.length)
            var identityCursor = start
            var isIdentity = true
            for part in parts {
                let units: ArraySlice<UInt16>
                switch part {
                case .text(let literal): units = literal[...]
                case .capture(let index):
                    let range = local(match.range(at: index))
                    guard range.location != NSNotFound else { continue }
                    let upper = NSMaxRange(range)
                    guard isScalarBoundary(range.location), isScalarBoundary(upper) else { return }
                    units = source.units[range.location..<upper]
                }
                guard units.count <= remaining else { return }
                remaining -= units.count
                if isIdentity {
                    let upper = identityCursor + min(units.count, end - identityCursor)
                    isIdentity = units.count == upper - identityCursor
                        && units.elementsEqual(source.units[identityCursor..<upper])
                    identityCursor = upper
                }
            }
            if output == nil { output = source.emptyCopy() }
            output?.append(source, cursor..<start)
            if isIdentity, identityCursor == end {
                output?.append(source, start..<end)
            } else {
                for part in parts {
                    switch part {
                    case .text(let units):
                        output?.insert(units, at: start, in: source, fallbackByte: fallbackByte)
                    case .capture(let index):
                        let range = local(match.range(at: index))
                        if range.location != NSNotFound {
                            output?.insert(source.units[range.location..<NSMaxRange(range)], at: start,
                                           in: source, fallbackByte: fallbackByte)
                        }
                    }
                }
            }
            cursor = end
            length = lengthLimit - remaining
            applied += 1
        }
        guard !interrupted else { return nil }
        let progressOverrun = max(0, progress - originalLength)
        guard var output else { return (source, 0, progressOverrun) }
        output.append(source, cursor..<originalLength)
        return (output, applied, progressOverrun)
    }

    private static func forEachLine(
        in units: [UInt16], scanningFrom scanStart: Int = 0, _ visit: (Range<Int>, Range<Int>) -> Void
    ) {
        var start = 0
        var index = scanStart
        while index < units.count {
            guard TextLineBreak.contains(units[index]) else {
                index += 1
                continue
            }
            let end = index + (index + 1 < units.count && TextLineBreak.isCRLF(units[index], units[index + 1]) ? 2 : 1)
            visit(start..<index, index..<end)
            start = end
            index = end
        }
        if start < index { visit(start..<index, index..<index) }
    }

    private static func isHorizontalSpace(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x0009, 0x0020, 0x00A0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000: return true
        default: return false
        }
    }

    private static func isBlankLineUnit(_ unit: UInt16) -> Bool {
        unit == 0xFEFF || isHorizontalSpace(unit)
    }

    private static func formatLines(
        _ input: Buffer, options: Options, lengthLimit: Int, lineState: inout LineFormatState, isFinal: Bool
    ) -> Buffer {
        var source = input
        var scanStart = 0
        var limit = lengthLimit
        if var partialLine = lineState.partialLine {
            lineState.partialLine = nil
            scanStart = partialLine.units.count - (partialLine.units.last == 0x0D ? 1 : 0)
            limit += min(partialLine.units.count, Int.max - limit)
            partialLine.append(input, input.units.indices)
            partialLine.includesEnd = input.includesEnd
            source = partialLine
        }
        if case .deferred(let blank)? = lineState.pendingBlank {
            limit += min(blank.units.count, Int.max - limit)
        }

        var output = input.emptyCopy()
        var additions: [(position: Int, ending: ArraySlice<UInt16>, anchor: Int)] = []
        var previousEnding = lineState.previousEnding[...]
        var trailingLine: Range<Int>?
        forEachLine(in: source.units, scanningFrom: scanStart) { body, ending in
            if !isFinal, ending.upperBound == source.units.count,
               ending.isEmpty || (ending.count == 1 && source.units[ending.lowerBound] == 0x0D) {
                trailingLine = body.lowerBound..<ending.upperBound
                return
            }
            var trimmedEnd = body.upperBound
            while trimmedEnd > body.lowerBound, isHorizontalSpace(source.units[trimmedEnd - 1]) {
                trimmedEnd -= 1
            }
            if source.units[body.lowerBound..<trimmedEnd].allSatisfy(isBlankLineUnit) {
                let blank = options.trimTrailingWhitespace ? ending : body.lowerBound..<ending.upperBound
                switch options.blankLineMode {
                case .original:
                    output.append(source, blank)
                    lineState.pendingBlank = .emitted
                case .collapseExcess:
                    if lineState.pendingBlank == nil {
                        output.append(source, blank)
                        lineState.pendingBlank = .emitted
                    }
                case .singleBetweenParagraphs:
                    if lineState.previousDialogue != nil, lineState.pendingBlank == nil {
                        lineState.pendingBlank = .deferred(source.copy(blank))
                    }
                case .stripAll:
                    break
                }
                return
            }

            let dialogue = options.spaceAroundDialogue
                && isStandaloneDialogue(source.units, in: body.lowerBound..<trimmedEnd)
            if let previousDialogue = lineState.previousDialogue {
                if case .deferred(let blank)? = lineState.pendingBlank {
                    output.append(blank, blank.units.indices)
                } else if lineState.pendingBlank == nil,
                          options.blankLineMode == .singleBetweenParagraphs || previousDialogue != dialogue {
                    additions.append((output.units.count, previousEnding, body.lowerBound))
                }
            }
            let visibleBody = body.lowerBound..<(options.trimTrailingWhitespace ? trimmedEnd : body.upperBound)
            output.append(source, visibleBody)
            output.append(source, ending)
            lineState.previousDialogue = dialogue
            previousEnding = source.units[ending]
            lineState.pendingBlank = nil
        }

        if isFinal {
            lineState = LineFormatState()
        } else {
            lineState.previousEnding = Array(previousEnding)
            if let trailingLine {
                lineState.partialLine = trailingLine.lowerBound == 0 ? source : source.copy(trailingLine)
            }
        }

        guard !additions.isEmpty else { return output }
        var spaced = output.emptyCopy()
        var cursor = 0
        var remaining = limit - output.units.count
        for (position, ending, anchor) in additions where ending.count <= remaining {
            spaced.append(output, cursor..<position)
            spaced.insert(ending, at: anchor, in: source, fallbackByte: 0)
            cursor = position
            remaining -= ending.count
        }
        spaced.append(output, cursor..<output.units.count)
        return spaced
    }

    private enum Quote: Int, CaseIterable {
        case straight, curly, corner, doubleCorner, singleCurly

        init?(opening unit: UInt16) {
            switch unit {
            case 0x22: self = .straight
            case 0x201C: self = .curly
            case 0x300C: self = .corner
            case 0x300E: self = .doubleCorner
            case 0x2018: self = .singleCurly
            default: return nil
            }
        }

        init?(closing unit: UInt16) {
            switch unit {
            case 0x22: self = .straight
            case 0x201D: self = .curly
            case 0x300D: self = .corner
            case 0x300F: self = .doubleCorner
            case 0x2019: self = .singleCurly
            default: return nil
            }
        }
    }

    private static func isStandaloneDialogue(_ units: [UInt16], in body: Range<Int>) -> Bool {
        var cursor = body.lowerBound
        var found = false
        while cursor < body.upperBound {
            while cursor < body.upperBound, isHorizontalSpace(units[cursor]) { cursor += 1 }
            if cursor == body.upperBound { break }
            guard let quote = Quote(opening: units[cursor]) else { return false }
            cursor += 1
            var depth = 1
            var escaped = false
            while cursor < body.upperBound, depth > 0 {
                let unit = units[cursor]
                cursor += 1
                if !escaped {
                    if Quote(closing: unit) == quote { depth -= 1 }
                    else if Quote(opening: unit) == quote { depth += 1 }
                }
                escaped = !escaped && unit == 0x5C
            }
            guard depth == 0 else { return false }
            found = true
        }
        return found
    }

    private static func dialogueSpans(in text: String) -> [UTF16Span] {
        let units = TextUnits.utf16(text)
        let limit = 1_200
        var openings = Array(repeating: [Int](), count: Quote.allCases.count)
        var candidates: [UTF16Span] = []
        forEachLine(in: units) { body, ending in
            if units[body].allSatisfy(isBlankLineUnit) {
                for index in openings.indices { openings[index].removeAll(keepingCapacity: true) }
                return
            }
            var escaped = false
            for index in body {
                let unit = units[index]
                if !escaped {
                    if let quote = Quote(closing: unit),
                       let start = openings[quote.rawValue].popLast(), index - start < limit {
                        candidates.append(UTF16Span(location: start, length: index - start + 1))
                    } else if let quote = Quote(opening: unit) {
                        openings[quote.rawValue].append(index)
                    }
                }
                escaped = !escaped && unit == 0x5C
            }
            if !ending.isEmpty, units[ending.lowerBound] == TextLineBreak.paragraphSeparator {
                for index in openings.indices { openings[index].removeAll(keepingCapacity: true) }
            }
        }
        candidates.sort { $0.location < $1.location }
        var end = 0
        return candidates.filter { span in
            guard span.location >= end else { return false }
            end = span.location + span.length
            return true
        }
    }

    private enum WordKind { case alphabetic, cjk }

    private static func wordKind(_ character: Character) -> WordKind? {
        guard let scalar = character.unicodeScalars.first, scalar.properties.isAlphabetic else { return nil }
        switch scalar.value {
        case 0x1100...0x11FF, 0x3040...0x30FF, 0x3130...0x318F, 0x31F0...0x31FF,
             0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA960...0xA97F, 0xAC00...0xD7FF,
             0xF900...0xFAFF, 0xFF66...0xFF9F, 0x1AFF0...0x1B16F, 0x20000...0x323AF,
             0x3005, 0x3007:
            return .cjk
        default:
            return .alphabetic
        }
    }

    private static func bionicSpans(in text: String) -> [UTF16Span] {
        var spans: [UTF16Span] = []
        var wordStart = text.startIndex
        var wordOffset = 0
        var wordCount = 0
        var wordKind: WordKind?
        var offset = 0
        func finishWord() {
            guard wordCount >= 2, let wordKind else { return }
            let count: Int
            switch wordKind {
            case .alphabetic: count = min(wordCount - 1, (wordCount * 2 + 4) / 5)
            case .cjk:
                if wordCount <= 3 { count = 1 }
                else if wordCount <= 6 { count = 2 }
                else { count = (wordCount * 38 + 99) / 100 }
            }
            let end = text.index(wordStart, offsetBy: count)
            spans.append(UTF16Span(location: wordOffset, length: text[wordStart..<end].utf16.count))
        }
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let kind = Self.wordKind(character)
            if kind != wordKind {
                finishWord()
                wordStart = index
                wordOffset = offset
                wordCount = 0
                wordKind = kind
            }
            if kind != nil { wordCount += 1 }
            offset += character.utf16.count
            text.formIndex(after: &index)
        }
        finishWord()
        return spans
    }
}
