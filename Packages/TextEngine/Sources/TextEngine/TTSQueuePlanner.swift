public struct TTSQueuePlanner: Sendable {
    // Speech text may differ from the caller's source; the range uses source UTF-16.
    public struct Sentence: Sendable, Hashable {
        public let text: String
        public let sourceRange: Range<Int>

        public init(text: String, sourceRange: Range<Int>) {
            self.text = text
            self.sourceRange = sourceRange
        }
    }

    // Tokens do not identify their planner; never pass one to another planner.
    public struct Token: Sendable, Hashable {
        public let generation: UInt64
        public let sentenceIndex: Int
    }

    public struct Item: Sendable, Hashable {
        public let sentence: Sentence
        public let token: Token
    }

    public let lookahead: Int
    public private(set) var generation: UInt64 = 0
    public private(set) var sentenceIndex: Int
    public var sentenceCount: Int { sentences.count }

    private var sentences: [Sentence]
    private var nextToEnqueue: Int

    public init(sentences: [Sentence] = [], lookahead: Int = 3, startingAt sentenceIndex: Int = 0) {
        self.sentences = sentences
        self.lookahead = max(0, lookahead)
        self.sentenceIndex = min(max(0, sentenceIndex), sentences.count)
        nextToEnqueue = self.sentenceIndex
    }

    public mutating func append(_ sentences: [Sentence]) {
        self.sentences.append(contentsOf: sentences)
    }

    // Restart invalidates callbacks but does not stop the synthesizer's queue.
    public mutating func restart(at sentenceIndex: Int, sentences replacement: [Sentence]? = nil) {
        generation += 1
        if let replacement { sentences = replacement }
        self.sentenceIndex = min(max(0, sentenceIndex), sentences.count)
        nextToEnqueue = self.sentenceIndex
    }

    public mutating func enqueueAvailable() -> [Item] {
        let waiting = min(lookahead, max(0, sentences.count - sentenceIndex - 1))
        let end = min(sentences.count, sentenceIndex + waiting + (sentenceIndex < sentences.count ? 1 : 0))
        let start = nextToEnqueue
        nextToEnqueue = end
        return (start..<end).map { index in
            Item(sentence: sentences[index], token: Token(generation: generation, sentenceIndex: index))
        }
    }

    public func isCurrent(_ token: Token) -> Bool {
        token.generation == generation && token.sentenceIndex == sentenceIndex && sentenceIndex < nextToEnqueue
    }

    @discardableResult
    public mutating func didFinish(_ token: Token) -> Bool {
        guard isCurrent(token) else { return false }
        sentenceIndex += 1
        return true
    }
}

public struct TTSVoiceDescriptor: Sendable, Hashable {
    public enum Quality: Int, Sendable, Hashable {
        case `default`, enhanced, premium
    }

    public let identifier: String
    public let languageCode: String
    public let quality: Quality

    public init(identifier: String, languageCode: String, quality: Quality) {
        self.identifier = identifier
        self.languageCode = languageCode
        self.quality = quality
    }
}

public enum TTSVoiceFallback {
    public static func select(
        bookVoiceID: String? = nil,
        preferredVoiceIDs: [String: String] = [:],
        textLanguage: String,
        availableVoices: [TTSVoiceDescriptor]
    ) -> TTSVoiceDescriptor? {
        if let bookVoiceID, let voice = availableVoices.first(where: { $0.identifier == bookVoiceID }) {
            return voice
        }
        guard let text = LanguageTag(textLanguage) else { return nil }
        let candidates = availableVoices.compactMap { voice -> (voice: TTSVoiceDescriptor, rank: Int)? in
            guard let tag = LanguageTag(voice.languageCode), let rank = text.match(tag) else { return nil }
            return (voice, rank)
        }
        let byID = Dictionary(candidates.map { ($0.voice.identifier, $0.voice) }, uniquingKeysWith: { first, _ in first })
        let preferences = preferredVoiceIDs.compactMap { key, id -> (key: String, rank: Int, voice: TTSVoiceDescriptor)? in
            guard let tag = LanguageTag(key), let rank = text.match(tag), let voice = byID[id] else { return nil }
            return (key, rank, voice)
        }
        if let preferred = preferences.min(by: { (-$0.rank, $0.key) < (-$1.rank, $1.key) }) {
            return preferred.voice
        }
        return candidates.min {
            (-$0.voice.quality.rawValue, -$0.rank, $0.voice.identifier) <
            (-$1.voice.quality.rawValue, -$1.rank, $1.voice.identifier)
        }?.voice
    }

    private struct LanguageTag {
        let parts: [Substring]
        let script: Substring?
        let region: Substring?

        init?(_ code: String) {
            let normalized = code.drop(while: \.isWhitespace).reversed().drop(while: \.isWhitespace).reversed()
            let parts = String(normalized).lowercased().split(omittingEmptySubsequences: false) { $0 == "-" || $0 == "_" }
            guard let language = parts.first, (2...8).contains(language.count), language.utf8.allSatisfy(Self.isLetter),
                  !parts.dropFirst().contains(where: \.isEmpty) else { return nil }
            self.parts = parts
            let qualifiers = parts.dropFirst().prefix { $0.count > 1 }
            script = qualifiers.first { $0.count == 4 && $0.utf8.allSatisfy(Self.isLetter) }
            region = qualifiers.first {
                ($0.count == 2 && $0.utf8.allSatisfy(Self.isLetter)) ||
                ($0.count == 3 && $0.utf8.allSatisfy { (48...57).contains($0) })
            }
        }

        private static func isLetter(_ byte: UInt8) -> Bool { (97...122).contains(byte) }

        func match(_ other: Self) -> Int? {
            guard parts[0] == other.parts[0] else { return nil }
            if let script, let otherScript = other.script, script != otherScript { return nil }
            if parts == other.parts { return 4 }
            if let region, region == other.region { return 3 }
            if let script, script == other.script { return 2 }
            return other.region == nil ? 1 : 0
        }
    }
}
