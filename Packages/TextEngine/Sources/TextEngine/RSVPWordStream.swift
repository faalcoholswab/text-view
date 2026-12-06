public struct RSVPWordStream: Sendable {
    public struct Token: Sendable, Hashable {
        public let text: String
        // Source UTF-16 offsets, including whitespace that the displayed text collapses.
        public let sourceRange: Range<Int>
        // The pivot is a Character index in the display text, not a source UTF-16 offset.
        public let orpIndex: Int
        public let durationMilliseconds: Int
        public let wordRange: Range<Int>
    }

    public let tokens: [Token]
    public let wordCount: Int

    public init(text: String, wordsPerMinute: Int, wordsPerChunk: Int = 1) {
        self.init(text: text, wordsPerMinute: wordsPerMinute, wordsPerChunk: wordsPerChunk, checkpoint: {})
    }

    public init(
        text: String, wordsPerMinute: Int, wordsPerChunk: Int = 1, checkpointWords: Int = 512,
        checkpointCharacters: Int = 4096, checkpoint: () throws -> Void
    ) rethrows {
        let stride = max(1, checkpointWords)
        let chunkSize = min(3, max(1, wordsPerChunk))
        let baseMilliseconds = 60_000 / Double(max(1, wordsPerMinute))
        var result: [Token] = []
        var scanner = Scanner(text: text, checkpointCharacters: checkpointCharacters)
        var wordCount = 0
        var chunkStart = 0
        var sourceStart = 0
        var sourceEnd = 0
        var display = ""
        var pivot = 0
        var milliseconds = 0.0

        func flush(pause: Pause) {
            guard wordCount > chunkStart else { return }
            result.append(Token(
                text: display, sourceRange: sourceStart..<sourceEnd,
                orpIndex: pivot, durationMilliseconds: max(1, Int((milliseconds * pause.multiplier).rounded())),
                wordRange: chunkStart..<wordCount
            ))
            chunkStart = wordCount
            display = ""
            milliseconds = 0
        }

        try checkpoint()
        while let word = try scanner.next(checkpoint) {
            if wordCount % stride == stride - 1 { try checkpoint() }
            if wordCount == chunkStart {
                sourceStart = word.range.lowerBound
                pivot = word.prefixLength + Self.orpIndex(forCharacterCount: word.length)
            } else if sourceEnd < word.range.lowerBound {
                display.append(" ")
            }
            display.append(contentsOf: word.text)
            sourceEnd = word.range.upperBound
            wordCount += 1
            milliseconds += baseMilliseconds * (word.length >= 9 ? 1.3 : 1)
            if word.pause != .none || wordCount - chunkStart == chunkSize {
                flush(pause: word.pause)
            }
        }
        flush(pause: .none)
        tokens = result
        self.wordCount = wordCount
    }

    public static func orpIndex(forCharacterCount count: Int) -> Int {
        switch count {
        case ...1: return 0
        case 2...5: return 1
        case 6...9: return 2
        case 10...13: return 3
        default: return 4
        }
    }

    public func tokenIndex(containingUTF16Offset offset: Int) -> Int? {
        let index = firstToken(endingAfter: offset, in: \.sourceRange)
        guard index < tokens.count, tokens[index].sourceRange.contains(offset) else { return nil }
        return index
    }

    public func tokenIndex(rewindingWords count: Int = 10, from tokenIndex: Int) -> Int? {
        let index = min(max(0, tokenIndex), tokens.count)
        let start = index < tokens.count ? tokens[index].wordRange.lowerBound : wordCount
        let word = start - min(start, max(0, count))
        guard word < wordCount else { return nil }
        return firstToken(endingAfter: word, in: \.wordRange)
    }

    private func firstToken(endingAfter offset: Int, in range: KeyPath<Token, Range<Int>>) -> Int {
        var lower = 0
        var upper = tokens.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if tokens[middle][keyPath: range].upperBound <= offset { lower = middle + 1 }
            else { upper = middle }
        }
        return lower
    }

    private enum Pause: Int {
        case none, clause, sentence

        var multiplier: Double {
            switch self {
            case .none: return 1
            case .clause: return 1.25
            case .sentence: return 1.75
            }
        }
    }

    private struct Scanner {
        let text: String
        var index: String.Index
        var offset = 0
        private let checkpointCharacters: Int
        private var sinceCheckpoint = 0

        init(text: String, checkpointCharacters: Int) {
            self.text = text
            index = text.startIndex
            self.checkpointCharacters = max(1, checkpointCharacters)
        }

        var current: Character? { index == text.endIndex ? nil : text[index] }

        mutating func advance(_ checkpoint: () throws -> Void) rethrows {
            let next = text.index(after: index)
            offset += text[index..<next].utf16.count
            index = next
            sinceCheckpoint += 1
            if sinceCheckpoint >= checkpointCharacters {
                sinceCheckpoint = 0
                try checkpoint()
            }
        }

        mutating func next(
            _ checkpoint: () throws -> Void
        ) rethrows -> (text: Substring, range: Range<Int>, prefixLength: Int, length: Int, pause: Pause)? {
            while current?.isWhitespace == true { try advance(checkpoint) }
            guard current != nil else { return nil }
            let start = index
            let startOffset = offset
            var prefix = 0
            var pause = Pause.none

            while let mark = current, mark.isPunctuation {
                pause = Self.strongerPause(after: mark, than: pause)
                prefix += 1
                try advance(checkpoint)
            }
            guard let first = current, !first.isWhitespace else {
                return (text[start..<index], startOffset..<offset, 0, 0, pause)
            }
            pause = .none
            try advance(checkpoint)
            var length = 1
            if Self.isRunCharacter(first) {
                var previous = first
                while let character = current {
                    if !Self.isRunCharacter(character) {
                        let next = text.index(after: index)
                        guard next != text.endIndex, Self.isRunCharacter(text[next]),
                              Self.joiners.contains(character) ||
                                (Self.numericJoiners.contains(character) && previous.isNumber && text[next].isNumber)
                        else { break }
                    }
                    try advance(checkpoint)
                    length += 1
                    previous = character
                }
            }

            while let mark = current, mark.isPunctuation, !Self.openers.contains(mark) {
                pause = Self.strongerPause(after: mark, than: pause)
                try advance(checkpoint)
            }
            return (text[start..<index], startOffset..<offset, prefix, length, pause)
        }

        private static let openers = Set("“‘«‹([{「『（［｛【《〈")
        private static let joiners = TextWordBoundary.joiners
        private static let numericJoiners = TextWordBoundary.numericJoiners
        private static let sentenceMarks = Set(".!?。！？…．｡")
        private static let clauseMarks = Set(",;:，、；：–—")

        private static func strongerPause(after mark: Character, than previous: Pause) -> Pause {
            if sentenceMarks.contains(mark) { return .sentence }
            if previous == .none && clauseMarks.contains(mark) { return .clause }
            return previous
        }

        private static func isRunCharacter(_ character: Character) -> Bool {
            TextWordBoundary.isRunCharacter(character)
        }
    }
}
