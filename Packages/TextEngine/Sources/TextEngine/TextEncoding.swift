import Foundation

public enum TextEncodingKind: String, Codable, CaseIterable, Sendable, Hashable {
    case utf8, utf16LE, utf16BE, utf32LE, utf32BE, cp949
    case shiftJIS, eucJP, gb18030, big5, windows1252

    public var displayName: String {
        switch self {
        case .utf8: return "UTF-8"
        case .utf16LE: return "UTF-16 LE"
        case .utf16BE: return "UTF-16 BE"
        case .utf32LE: return "UTF-32 LE"
        case .utf32BE: return "UTF-32 BE"
        case .cp949: return "EUC-KR / CP949"
        case .shiftJIS: return "Shift_JIS / CP932"
        case .eucJP: return "EUC-JP"
        case .gb18030: return "GB18030"
        case .big5: return "Big5"
        case .windows1252: return "Windows-1252"
        }
    }

    var hasLegacyMultibyteUnits: Bool {
        switch self {
        case .cp949, .shiftJIS, .eucJP, .gb18030, .big5: return true
        default: return false
        }
    }
}

public struct TextEncodingDetection: Sendable, Equatable {
    public enum Basis: String, Sendable, Equatable { case byteOrderMark, validated, heuristic, fallback, override }
    public let encoding: TextEncodingKind
    public let bomLength: Int
    public let basis: Basis
}

struct TextEncodingProbe {
    static let sampleLimit = 16 * 1024
    private static let byteOrderMarks: [(encoding: TextEncodingKind, bytes: [UInt8])] = [
        (.utf32LE, [0xFF, 0xFE, 0x00, 0x00]),
        (.utf32BE, [0x00, 0x00, 0xFE, 0xFF]),
        (.utf8, [0xEF, 0xBB, 0xBF]),
        (.utf16LE, [0xFF, 0xFE]),
        (.utf16BE, [0xFE, 0xFF]),
    ]

    private var sample: [UInt8] = []
    private var result: TextEncodingDetection?
    private let encodingOverride: TextEncodingKind?

    init(encodingOverride: TextEncodingKind? = nil) {
        self.encodingOverride = encodingOverride
    }

    // A nil result means more bytes are needed to disambiguate the BOM or
    // complete the bounded sample. An override changes encoding, not BOM length.
    mutating func append(_ bytes: [UInt8], isAtEnd: Bool) -> TextEncodingDetection? {
        if let result { return result }
        let remaining = Self.sampleLimit - sample.count
        sample.append(contentsOf: bytes.prefix(remaining))
        if !isAtEnd && Self.byteOrderMarks.contains(where: {
            $0.bytes.count > sample.count && $0.bytes.starts(with: sample)
        }) {
            return nil
        }

        let mark = Self.byteOrderMarks.first { sample.starts(with: $0.bytes) }
        if let encodingOverride {
            return finish(encodingOverride, bomLength: mark?.bytes.count ?? 0, basis: .override)
        }
        if let mark {
            return finish(mark.encoding, bomLength: mark.bytes.count, basis: .byteOrderMark)
        }
        guard isAtEnd || sample.count == Self.sampleLimit else { return nil }
        let wholeSample = isAtEnd && bytes.count <= remaining
        // BOM-less UTF-16 containing ASCII is also valid UTF-8 because NUL is U+0000.
        // Evaluate UTF-16 NUL-byte parity before UTF-8 validation whenever NULs appear.
        if sample.contains(0), let utf16 = Self.guessUTF16(sample) {
            return finish(utf16, basis: .heuristic)
        }
        switch Self.utf8Validity(sample) {
        case .complete:
            return finish(.utf8, basis: .validated)
        case .incompleteTail where !wholeSample:
            return finish(.utf8, basis: .validated)
        default:
            break
        }
        if let best = Self.guessLegacy(sample, incompleteAllowed: !wholeSample) {
            return finish(best, basis: .heuristic)
        }
        return finish(.cp949, basis: .fallback)
    }

    private mutating func finish(
        _ encoding: TextEncodingKind, bomLength: Int = 0, basis: TextEncodingDetection.Basis
    ) -> TextEncodingDetection {
        let detection = TextEncodingDetection(encoding: encoding, bomLength: bomLength, basis: basis)
        result = detection
        return detection
    }

    private enum UTF8Validity { case complete, incompleteTail, invalid }

    private static func utf8Validity(_ bytes: [UInt8]) -> UTF8Validity {
        var index = 0
        while index < bytes.count {
            let step = TextBoundaries.utf8(bytes, at: index)
            guard !step.invalid else { return .invalid }
            // A valid but short step can only be a scalar cut off by the sample end.
            if step.width < expectedUTF8Width(bytes[index]) { return .incompleteTail }
            index += step.width
        }
        return .complete
    }

    private static func expectedUTF8Width(_ lead: UInt8) -> Int {
        switch lead {
        case 0xC2...0xDF: return 2
        case 0xE0...0xEF: return 3
        case 0xF0...0xF4: return 4
        default: return 1
        }
    }

    private static func guessUTF16(_ bytes: [UInt8]) -> TextEncodingKind? {
        let pairs = bytes.count / 2
        guard pairs >= 2 else { return nil }
        var evenNULs = 0
        var oddNULs = 0
        for pair in 0..<pairs {
            if bytes[pair * 2] == 0 { evenNULs += 1 }
            if bytes[pair * 2 + 1] == 0 { oddNULs += 1 }
        }
        if oddNULs * 2 >= pairs && evenNULs * 4 < pairs { return .utf16LE }
        if evenNULs * 2 >= pairs && oddNULs * 4 < pairs { return .utf16BE }
        return nil
    }

    private static let legacyCandidates: [TextEncodingKind] = [.cp949, .shiftJIS, .eucJP, .gb18030, .big5, .windows1252]
    private static let korean = ScalarBits(("이가은는을를에의도한하다있없고지나사람말그것들게되수보아우리너글국세계문장소설했"
        + "안녕제화회권부편절막시작처음첫마지금앞뒤끝밤낮눈빛길집달해별산바다봄여름가을겨울"
        + "가장작큰좋많적같다시새더그런저여기거이야읽쓰생각마음하늘날물손속밖동남북서중분").unicodeScalars)
    private static let japanese = ScalarBits("のにはをがでとてたしならないするますですかもれこれいることあるからまで日本語物語東京今日".unicodeScalars)
    private static let commonHan = ScalarBits(("的一是不了在人有我他這这個个上中大來来到時时為为說说能生家看下多明日文字故事世界城市"
        + "你也和好很孩子小前年今天天地氣气山水百里心同回高見见山海新老春夏秋冬快慢東东西南北京都城第章上下"
        + "学學校門门國国民們们长長夜光月開开進进主意思知名書书話话請请再自只次道方行入出手走正真分原用全樂乐"
        + "而以就要可以如但又與与些其成過过什麼么得無无最常現现實实當当特別别兩两動动然後后經经過过").unicodeScalars)
    private static let simplified = ScalarBits("这国们说话书门马风云见让时发后过还东车里个么开关头听学电体万别应长无间问简读汉语龙边广亲从样与对当线书乐".unicodeScalars)
    private static let traditional = ScalarBits("這國們說話書門馬風雲見讓時發後過還東車裡個麼開關頭聽學電體萬別應長無間問簡讀漢語龍邊廣親從樣與對當線臺灣樂".unicodeScalars)
    private static let westernPunctuation = ScalarBits("€‘’“”–—…•".unicodeScalars)
    private static let westernExtendedLetters = ScalarBits("ŒœŠšŽžŸ".unicodeScalars)

    private static func guessLegacy(_ bytes: [UInt8], incompleteAllowed: Bool) -> TextEncodingKind? {
        var best: (kind: TextEncodingKind, score: Int)?
        let hasASCIILetters = bytes.lazy.filter {
            (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0)
        }.prefix(2).count == 2
        for kind in legacyCandidates {
            var end = bytes.count
            if incompleteAllowed && kind.hasLegacyMultibyteUnits {
                var i = 0
                while i < end {
                    let step = TextBoundaries.legacy(kind, in: bytes, at: i)
                    if step.incomplete { end = i; break }
                    i += step.width
                }
            }
            guard let text = try? TextDecoder.decode(bytes[..<end], as: kind) else { continue }
            let scalars = text.unicodeScalars
            // Hoisted: comparing raw-value enums with == compares their raw strings.
            let isKorean = kind == .cp949, isGB18030 = kind == .gb18030, isBig5 = kind == .big5
            let isJapanese = kind == .shiftJIS || kind == .eucJP, isWestern = kind == .windows1252
            var score = 0
            var evidence = 0
            var replacements = 0
            var hanCount = 0
            var variantScore = 0
            var previous: ScriptUnit?
            for scalar in scalars {
                var unit: ScriptUnit?
                switch scalar.value {
                case 0xFFFD:
                    replacements += 1
                    score -= 24
                case 0x09, 0x0A, 0x0D:
                    break
                case 0...0x1F, 0x7F...0x9F, 0xE000...0xF8FF, 0xF0000...0xFFFFD, 0x100000...0x10FFFD:
                    score -= 18
                case 0xAC00...0xD7A3 where isKorean:
                    unit = .hangul
                    score += korean.contains(scalar) ? 11 : hangulShapeScore(scalar)
                    evidence += 1
                case 0x3041...0x3096, 0x30A1...0x30FA, 0x30FC:
                    if isJapanese {
                        score += japanese.contains(scalar) ? 11 : 7
                        evidence += 1
                    }
                case 0xFF61...0xFF9F:
                    unit = .halfwidthKana
                    if isJapanese {
                        // Halfwidth runs alone are weak evidence: a Han pair can
                        // decode into two halfwidth singles and inflate the score.
                        score += previous == .halfwidthKana ? 1 : 2
                        evidence += 1
                    }
                case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF:
                    unit = .han
                    hanCount += 1
                    score += commonHan.contains(scalar) ? 7 : 3
                    if isGB18030 && simplified.contains(scalar) { variantScore += 3 }
                    if isBig5 && traditional.contains(scalar) { variantScore += 3 }
                    if isGB18030 && traditional.contains(scalar) { variantScore -= 2 }
                    if isBig5 && simplified.contains(scalar) { variantScore -= 2 }
                    if isJapanese && japanese.contains(scalar) { score += 3 }
                    evidence += 1
                case 0x3000...0x303F, 0xFF01...0xFF60:
                    score += 2
                default:
                    if isWestern, hasASCIILetters, westernPunctuation.contains(scalar) {
                        score += 6
                        evidence += 1
                    } else if isWestern, hasASCIILetters,
                              westernExtendedLetters.contains(scalar)
                                || (0xC0...0xFF).contains(scalar.value) && scalar.properties.isAlphabetic {
                        score += 3
                        evidence += 1
                    } else if !scalar.isASCII {
                        score -= 1
                    }
                }
                // Mixed-script Korean is valid, but a script switch inside
                // a word is less evidence than ordinary Hangul or Han words.
                if isKorean, (previous == .hangul && unit == .han) || (previous == .han && unit == .hangul) {
                    score -= 6
                }
                previous = unit
            }
            // Script variants distinguish Chinese encodings in running text,
            // not whether a single competing scalar is Chinese in the first place.
            if hanCount > 1 { score += variantScore }
            // Prefer a conservative fallback for damaged short samples or
            // samples that only decode into noise.
            guard evidence > 0, score > 0, replacements <= end / 64 else { continue }
            if let best, score <= best.score { continue }
            best = (kind, score)
        }
        return best?.kind
    }

    private enum ScriptUnit { case hangul, han, halfwidthKana }

    /// Membership of BMP scalars, one bit each: the scoring loop tests several sets per scalar.
    private struct ScalarBits {
        private var words = [UInt64](repeating: 0, count: 0x10000 / 64)

        init(_ scalars: String.UnicodeScalarView) {
            for scalar in scalars {
                precondition(scalar.value < 0x10000, "Only BMP scalars")
                words[Int(scalar.value >> 6)] |= 1 << (scalar.value & 63)
            }
        }

        func contains(_ scalar: Unicode.Scalar) -> Bool {
            scalar.value < 0x10000 && words[Int(scalar.value >> 6)] & (1 << (scalar.value & 63)) != 0
        }
    }

    private static func hangulShapeScore(_ scalar: Unicode.Scalar) -> Int {
        let syllable = scalar.value - 0xAC00
        let vowel = (syllable / 28) % 21
        let coda = syllable % 28
        // Unlisted syllables still count. Complex vowels plus a coda, and
        // rarer consonant clusters by themselves, are weaker evidence.
        switch coda {
        case 3, 5, 6, 9...15, 18: return 5
        case 0: return 8
        default: return (10...11).contains(vowel) || (14...16).contains(vowel) || vowel == 19 ? 5 : 8
        }
    }
}
